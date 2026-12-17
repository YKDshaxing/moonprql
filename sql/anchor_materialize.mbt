///|
/// Materialize a `TableDecl` as a CTE (cached by `decl.id` and closed/open/drop-sort mode) and return its metadata.
fn Planner::materialize_table_decl(
  self : Planner,
  decl : @rq.TableDecl,
  force_alias_extra_singles : Bool,
  span : @syntax.Span,
  allow_drop_trailing_sort~ : Bool = false,
) -> Result[MaterializedTable, SqlError] {
  let cache = if force_alias_extra_singles {
    self.materialized_closed
  } else if allow_drop_trailing_sort &&
    self.table_decl_has_trailing_untaken_sort(decl) {
    self.materialized_drop_sort
  } else {
    self.materialized_open
  }
  match cache.get(decl.id) {
    Some(existing) => return Ok(existing)
    None => ()
  }
  if self.active_table_decls.contains(decl.id) {
    return Err(
      SqlError::new(
        InvalidIr,
        "cyclic table declaration dependency detected for table id \{decl.id}",
        span,
      ),
    )
  }
  self.active_table_decls.push(decl.id)
  let res : Result[MaterializedTable, SqlError] = match decl.relation.kind {
    Loop(initial_tref, self_ref, step) =>
      self.materialize_loop_table_decl(
        Some(decl.id),
        decl.relation.columns,
        initial_tref,
        self_ref,
        step,
        decl.relation.span,
      )
    ExternRef(parts) => {
      let from_sql = match self.quote_table_path(parts, decl.relation.span) {
        Ok(q) => q
        Err(e) => {
          let _ = self.active_table_decls.pop()
          return Err(e)
        }
      }
      let path_key = extern_table_path_key(parts)
      let mut has_wc = false
      for col in decl.relation.columns {
        match col {
          Wildcard => {
            has_wc = true
            break
          }
          Single(_) => ()
        }
      }
      let items : Array[SqlSelectItem] = []
      let pos_cols : Array[CtePosCol?] = []
      if has_wc || decl.relation.columns.is_empty() {
        items.push(Wildcard)
        for col in decl.relation.columns {
          match col {
            Wildcard => pos_cols.push(None)
            Single(Some(cname)) if !cname.is_empty() =>
              pos_cols.push(
                Some({
                  phys_name: cname,
                  projected_with_wildcard_same_name: false,
                  lost_affinity: false,
                  affinity_prov: ExternCol(path_key, ascii_to_lower(cname)),
                  collation_prov: HasCollation,
                }),
              )
            Single(_) => {
              let _ = self.active_table_decls.pop()
              return Err(
                SqlError::new(
                  InvalidIr,
                  "external table column cannot have an empty/anonymous name",
                  decl.relation.span,
                ),
              )
            }
          }
        }
        if pos_cols.is_empty() {
          pos_cols.push(None)
        }
      } else {
        let reserved = self.collect_reserved_internal_names()
        let used_names : Map[String, Bool] = Map([])
        for col in decl.relation.columns {
          match col {
            Single(Some(cname)) if !cname.is_empty() => {
              let q_src = match self.quote_ident(cname, decl.relation.span) {
                Ok(q) => q
                Err(e) => {
                  let _ = self.active_table_decls.pop()
                  return Err(e)
                }
              }
              let phys_name = if !used_names.contains(ascii_to_lower(cname)) {
                used_names.set(ascii_to_lower(cname), true)
                cname
              } else {
                self.alloc_internal_col_name(used_names, reserved)
              }
              let q_out = match
                self.quote_ident(phys_name, decl.relation.span) {
                Ok(q) => q
                Err(e) => {
                  let _ = self.active_table_decls.pop()
                  return Err(e)
                }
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
            _ => {
              let _ = self.active_table_decls.pop()
              return Err(
                SqlError::new(
                  InvalidIr,
                  "closed external table column must have a non-empty name",
                  decl.relation.span,
                ),
              )
            }
          }
        }
      }
      let cte_name = match self.alloc_cte_name(span) {
        Ok(n) => n
        Err(e) => {
          let _ = self.active_table_decls.pop()
          return Err(e)
        }
      }
      match
        self.push_cte(
          cte_name,
          Select({
            distinct_on: [],
            items,
            from: Some(from_sql),
            joins: [],
            wheres: [],
            group_by: [],
            havings: [],
            qualifies: [],
            order_by: [],
            pagination: NoPagination,
          }),
          false,
          span,
        ) {
        Ok(_) => ()
        Err(e) => {
          let _ = self.active_table_decls.pop()
          return Err(e)
        }
      }
      Ok({
        cte_name,
        pos_cols,
        unmat_sstring: NoUnmatSString,
        wildcard_has_extra_cols: false,
      })
    }
    Literal(col_names, rows) => {
      let (body, phys_names) = match
        self.build_literal_union_all_with_names(
          col_names,
          rows,
          true,
          decl.relation.span,
        ) {
        Ok(pair) => pair
        Err(e) => {
          let _ = self.active_table_decls.pop()
          return Err(e)
        }
      }
      let cte_name = match self.alloc_cte_name(span) {
        Ok(n) => n
        Err(e) => {
          let _ = self.active_table_decls.pop()
          return Err(e)
        }
      }
      match self.push_cte(cte_name, body, false, span) {
        Ok(_) => ()
        Err(e) => {
          let _ = self.active_table_decls.pop()
          return Err(e)
        }
      }
      let pos_cols : Array[CtePosCol?] = []
      let mut any_sstring = false
      for i in 0..<col_names.length() {
        let cname = phys_names[i]
        let (aff, coll, col_has_ss, is_mixed) = literal_col_info(rows, i)
        if col_has_ss {
          any_sstring = true
        }
        pos_cols.push(
          Some({
            phys_name: cname,
            projected_with_wildcard_same_name: false,
            lost_affinity: self.dialect == Sqlite && is_mixed,
            affinity_prov: aff,
            collation_prov: coll,
          }),
        )
      }
      Ok({
        cte_name,
        pos_cols,
        unmat_sstring: if any_sstring {
          FlattenableUnmatSString
        } else {
          NoUnmatSString
        },
        wildcard_has_extra_cols: false,
      })
    }
    SString(parts) => {
      let body = match self.build_sstring_body(parts, decl.relation.span) {
        Ok(b) => b
        Err(e) => {
          let _ = self.active_table_decls.pop()
          return Err(e)
        }
      }
      let cte_name = match self.alloc_cte_name(span) {
        Ok(n) => n
        Err(e) => {
          let _ = self.active_table_decls.pop()
          return Err(e)
        }
      }
      // Keep `materialized: false` here so ordinary consumers (e.g. `from raw | take 1`)
      // do not force full materialization; record `FlattenableUnmatSString` so consumers
      // with multi-ref, `JOIN`, or set operations materialize branch-locally.
      match self.push_cte(cte_name, body, false, span) {
        Ok(_) => ()
        Err(e) => {
          let _ = self.active_table_decls.pop()
          return Err(e)
        }
      }
      Ok({
        cte_name,
        pos_cols: [None],
        unmat_sstring: FlattenableUnmatSString,
        wildcard_has_extra_cols: false,
      })
    }
    Pipeline(inner_trs) =>
      match
        self.plan_pipeline(
          inner_trs,
          decl.relation.span,
          true,
          force_alias_extra_singles,
          allow_drop_trailing_sort~,
        ) {
        Ok((body, pos_cols, needs_mat, unmat_ss, wc_has_extra)) => {
          let cte_name = match self.alloc_cte_name(span) {
            Ok(n) => n
            Err(e) => {
              let _ = self.active_table_decls.pop()
              return Err(e)
            }
          }
          match self.push_cte(cte_name, body, needs_mat, span) {
            Ok(_) => ()
            Err(e) => {
              let _ = self.active_table_decls.pop()
              return Err(e)
            }
          }
          Ok({
            cte_name,
            pos_cols,
            unmat_sstring: if needs_mat {
              NoUnmatSString
            } else {
              unmat_ss
            },
            wildcard_has_extra_cols: wc_has_extra,
          })
        }
        Err(e) => Err(e)
      }
  }
  let _ = self.active_table_decls.pop()
  match res {
    Ok(mat) => {
      cache.set(decl.id, mat)
      Ok(mat)
    }
    Err(e) => Err(e)
  }
}

///|
/// Iterative (O(1) host call stack, cycle-safe) check whether `cid` belongs to
/// `stage.window_computes` or transitively references it through `stage.stage_computes`.
fn cid_depends_on_window_inner(
  stage : StageState,
  cid : Int32,
  visited : Map[Int32, Bool],
) -> Bool {
  let stack : Array[Int32] = [cid]
  while !stack.is_empty() {
    match stack.pop() {
      None => break
      Some(cur) => {
        if stage.window_computes.contains(cur) {
          return true
        }
        if visited.contains(cur) {
          continue
        }
        if stage.stage_computes.get(cur) is Some(comp) {
          visited.set(cur, true)
          let refs : Array[Int32] = []
          let seen : Map[Int32, Bool] = Map([])
          collect_expr_cids(comp.expr, refs, seen)
          for rcid in refs {
            if !visited.contains(rcid) {
              stack.push(rcid)
            }
          }
        }
      }
    }
  }
  false
}

///|
fn expr_depends_on_window_inner(
  stage : StageState,
  expr : @rq.Expr,
  visited : Map[Int32, Bool],
) -> Bool {
  if stage.window_computes.is_empty() {
    return false
  }
  let refs : Array[Int32] = []
  let seen : Map[Int32, Bool] = Map([])
  collect_expr_cids(expr, refs, seen)
  for rcid in refs {
    if cid_depends_on_window_inner(stage, rcid, visited) {
      return true
    }
  }
  false
}

///|
fn depends_on_window(stage : StageState, cid : Int32) -> Bool {
  if stage.window_computes.is_empty() {
    return false
  }
  cid_depends_on_window_inner(stage, cid, Map([]))
}

///|
fn expr_depends_on_window(stage : StageState, expr : @rq.Expr) -> Bool {
  if stage.window_computes.is_empty() {
    return false
  }
  expr_depends_on_window_inner(stage, expr, Map([]))
}

///|
/// Check whether a new window `Compute` (its function expression, `partition`, `sort`,
/// `frame`, or private `rank_exec_deps`) directly or indirectly references any existing
/// window in `stage.window_computes`.
fn Planner::window_compute_depends_on_window(
  self : Planner,
  stage : StageState,
  comp : @rq.Compute,
  win : @rq.Window,
) -> Bool {
  if stage.window_computes.is_empty() {
    return false
  }
  if expr_depends_on_window(stage, comp.expr) {
    return true
  }
  match self.rank_exec_deps.get(comp.id) {
    Some(win_deps) =>
      for dep_cid in win_deps {
        if depends_on_window(stage, dep_cid) {
          return true
        }
      }
    None => ()
  }
  for pcid in win.partition {
    if depends_on_window(stage, pcid) {
      return true
    }
  }
  for cs in win.sort {
    if depends_on_window(stage, cs.column) {
      return true
    }
  }
  match win.frame {
    Some(wf) => {
      match wf.start {
        Some(se) => if expr_depends_on_window(stage, se) { return true }
        None => ()
      }
      match wf.end {
        Some(ee) => if expr_depends_on_window(stage, ee) { return true }
        None => ()
      }
    }
    None => ()
  }
  false
}

///|
/// Return `true` when `stage` projects at least one live window function on `proj_cids`,
/// which SQLite executes as a coroutine (never flattened in a single scan, though restarted
/// per outer row if scanned inside a `JOIN` nested loop).
fn stage_cte_has_live_window(
  stage : StageState,
  proj_cids : Array[Int32],
) -> Bool {
  if stage.window_computes.is_empty() {
    return false
  }
  for cid in proj_cids {
    if depends_on_window(stage, cid) {
      return true
    }
  }
  false
}

///|
/// Classify the unmaterialized `SString` state exposed by a CTE emitted from `stage`
/// projecting `proj_cids` with `was_mat` (`AS MATERIALIZED`).
fn classify_stage_cte_unmat_sstring(
  stage : StageState,
  proj_cids : Array[Int32],
  was_mat : Bool,
  span : @syntax.Span,
) -> UnmatSStringKind {
  if was_mat {
    return NoUnmatSString
  }
  let own_ss = stage_projects_sstring(stage, proj_cids, span)
  if !own_ss && stage.unmat_sstring_source == NoUnmatSString {
    return NoUnmatSString
  }
  if stage_cte_has_live_window(stage, proj_cids) {
    return CoroutineUnmatSString
  }
  if own_ss || stage.unmat_sstring_source == FlattenableUnmatSString {
    FlattenableUnmatSString
  } else {
    CoroutineUnmatSString
  }
}

///|
/// Return `true` when `stage` produces a non-aggregate, non-live-window CTE on SQLite
/// (including `LIMIT`/`OFFSET` CTEs, which SQLite 3.53+ can flatten into an outer CTE and
/// rewrite `ORDER BY alias` into a second expression evaluation) whose projected expressions,
/// `WHERE`, `JOIN ON`, or `LIMIT`-paired `ORDER BY` contain a raw `SString` (potentially
/// volatile UDF), requiring `AS MATERIALIZED` so SQLite evaluates it once per input row.
fn Planner::cte_needs_sqlite_materialized(
  self : Planner,
  stage : StageState,
  proj_cids : Array[Int32],
  span : @syntax.Span,
) -> Bool {
  if self.dialect != Sqlite || stage.has_aggregate {
    return false
  }
  if !stage.window_computes.is_empty() {
    for cid in proj_cids {
      if depends_on_window(stage, cid) {
        return false
      }
    }
    if stage.has_take {
      for cs in stage.order_by {
        if depends_on_window(stage, cs.column) {
          return false
        }
      }
    }
  }
  if stage.has_join_on_sstring {
    return true
  }
  for pred in stage.wheres {
    if expr_contains_sstring(pred, stage.stage_computes, []) {
      return true
    }
  }
  if stage.has_take {
    for cs in stage.order_by {
      if expr_contains_sstring(
          { kind: ColumnRef(cs.column), span, },
          stage.stage_computes,
          [],
        ) {
        return true
      }
    }
  }
  for cid in proj_cids {
    if expr_contains_sstring(
        { kind: ColumnRef(cid), span, },
        stage.stage_computes,
        [],
      ) {
      return true
    }
  }
  false
}

///|
/// Check whether `cid` belongs to `stage.stage_computes` and transitively contains an `SString`.
fn stage_cid_uses_sstring_compute(stage : StageState, cid : Int32) -> Bool {
  if stage.stage_computes.is_empty() {
    return false
  }
  match stage.stage_computes.get(cid) {
    Some(comp) => expr_contains_sstring(comp.expr, stage.stage_computes, [cid])
    None => false
  }
}

///|
/// Check whether `expr` references any `stage_compute` that transitively contains an `SString`.
fn stage_expr_uses_sstring_compute(stage : StageState, expr : @rq.Expr) -> Bool {
  if stage.stage_computes.is_empty() {
    return false
  }
  let refs : Array[Int32] = []
  let seen : Map[Int32, Bool] = Map([])
  collect_expr_cids(expr, refs, seen)
  for cid in refs {
    if stage_cid_uses_sstring_compute(stage, cid) {
      return true
    }
  }
  false
}

///|
/// Check whether a window `Compute` (`comp.expr`, `win.partition`, `win.sort`, or `win.frame`)
/// references any `stage_compute` containing an `SString` (potentially volatile expression).
fn window_compute_uses_sstring_stage_compute(
  stage : StageState,
  comp : @rq.Compute,
  win : @rq.Window,
) -> Bool {
  if stage.stage_computes.is_empty() {
    return false
  }
  if stage_expr_uses_sstring_compute(stage, comp.expr) {
    return true
  }
  for pcid in win.partition {
    if stage_cid_uses_sstring_compute(stage, pcid) {
      return true
    }
  }
  for cs in win.sort {
    if stage_cid_uses_sstring_compute(stage, cs.column) {
      return true
    }
  }
  match win.frame {
    Some(wf) => {
      match wf.start {
        Some(se) =>
          if stage_expr_uses_sstring_compute(stage, se) {
            return true
          }
        None => ()
      }
      match wf.end {
        Some(ee) =>
          if stage_expr_uses_sstring_compute(stage, ee) {
            return true
          }
        None => ()
      }
    }
    None => ()
  }
  false
}

///|
/// Linear O(V + E) dialect-weighted counter for window `cid`s in `stage.window_computes`
/// reachable from `root_weights` through `stage.stage_computes`.
/// Stops immediately upon hitting a `window_compute` (never expands window internals).
/// Returns `true` if a compute cycle is detected inside `stage.stage_computes`.
fn count_stage_window_uses_batch(
  stage : StageState,
  dialect : Dialect,
  root_weights : Map[Int32, Int32],
  win_uses : Map[Int32, Int32],
) -> Bool {
  let state : Map[Int32, Int32] = Map([]) // 1 = visiting, 2 = done
  let adj : Map[Int32, Map[Int32, Int32]] = Map([])
  let post_order : Array[Int32] = []
  let dfs_stack : Array[(Int32, Bool)] = []
  for rcid, rw in root_weights {
    if rw > 0 {
      dfs_stack.push((rcid, false))
    }
  }
  while !dfs_stack.is_empty() {
    match dfs_stack.pop() {
      None => break
      Some((cid, is_exit)) =>
        if is_exit {
          if state.get(cid) == Some(1) {
            state.set(cid, 2)
            post_order.push(cid)
          }
        } else {
          if stage.window_computes.contains(cid) {
            continue
          }
          match state.get(cid) {
            Some(1) => return true
            Some(2) => continue
            _ => ()
          }
          if stage.stage_computes.get(cid) is Some(comp) {
            state.set(cid, 1)
            let child_counts : Map[Int32, Int32] = Map([])
            count_expr_cid_refs(comp.expr, dialect, child_counts)
            adj.set(cid, child_counts)
            dfs_stack.push((cid, true))
            for rcid, _ in child_counts {
              dfs_stack.push((rcid, false))
            }
          }
        }
    }
  }
  let acc : Map[Int32, Int32] = Map([])
  for rcid, rw in root_weights {
    if rw <= 0 {
      continue
    }
    if stage.window_computes.contains(rcid) {
      win_uses.set(rcid, sat_add_pos(win_uses.get(rcid).unwrap_or(0), rw))
    } else if adj.contains(rcid) {
      acc.set(rcid, sat_add_pos(acc.get(rcid).unwrap_or(0), rw))
    }
  }
  let mut idx = post_order.length() - 1
  while idx >= 0 {
    let cid = post_order[idx]
    idx -= 1
    let w = acc.get(cid).unwrap_or(0)
    if w > 0 {
      match adj.get(cid) {
        Some(child_counts) =>
          for rcid, mult in child_counts {
            let nw = sat_mul_pos(w, mult)
            if stage.window_computes.contains(rcid) {
              win_uses.set(
                rcid,
                sat_add_pos(win_uses.get(rcid).unwrap_or(0), nw),
              )
            } else if adj.contains(rcid) {
              acc.set(rcid, sat_add_pos(acc.get(rcid).unwrap_or(0), nw))
            }
          }
        None => ()
      }
    }
  }
  false
}

///|
/// Check whether any window `cid` in `sort_win_cids` is referenced directly or transitively
/// (through `stage.stage_computes` and downstream `Compute` chains) by any downstream
/// transform starting at `from_idx`.
fn Planner::sort_windows_used_downstream(
  self : Planner,
  stage : StageState,
  sort_win_cids : Map[Int32, Int32],
  transforms : Array[@rq.Transform],
  from_idx : Int32,
) -> Bool {
  let _ = self
  if sort_win_cids.is_empty() {
    return false
  }
  let tainted : Map[Int32, Bool] = Map([])
  for wcid, _ in sort_win_cids {
    tainted.set(wcid, true)
  }
  // Iterative O(V + E) reverse-graph BFS over `stage.stage_computes` to find every
  // stage compute that transitively depends on a window in `sort_win_cids`.
  let dependents : Map[Int32, Array[Int32]] = Map([])
  for cid, comp in stage.stage_computes {
    if stage.window_computes.contains(cid) {
      continue
    }
    let refs : Array[Int32] = []
    let rseen : Map[Int32, Bool] = Map([])
    collect_expr_cids(comp.expr, refs, rseen)
    for rcid in refs {
      match dependents.get(rcid) {
        Some(arr) => arr.push(cid)
        None => dependents.set(rcid, [cid])
      }
    }
  }
  let bfs_queue : Array[Int32] = []
  for wcid, _ in sort_win_cids {
    bfs_queue.push(wcid)
  }
  let mut q_idx = 0
  while q_idx < bfs_queue.length() {
    let cur = bfs_queue[q_idx]
    q_idx += 1
    if dependents.get(cur) is Some(deps) {
      for dep_cid in deps {
        if !tainted.contains(dep_cid) &&
          !stage.window_computes.contains(dep_cid) {
          tainted.set(dep_cid, true)
          bfs_queue.push(dep_cid)
        }
      }
    }
  }
  let expr_hits_tainted = fn(expr : @rq.Expr) -> Bool {
    let refs : Array[Int32] = []
    let seen : Map[Int32, Bool] = Map([])
    collect_expr_cids(expr, refs, seen)
    for cid in refs {
      if tainted.contains(cid) {
        return true
      }
    }
    false
  }
  for ti in from_idx..<transforms.length() {
    match transforms[ti] {
      Compute(comp) => {
        let mut hits = expr_hits_tainted(comp.expr)
        match comp.window {
          Some(win) => {
            if !hits {
              for pcid in win.partition {
                if tainted.contains(pcid) {
                  hits = true
                  break
                }
              }
            }
            if !hits {
              for cs in win.sort {
                if tainted.contains(cs.column) {
                  hits = true
                  break
                }
              }
            }
            if !hits {
              match win.frame {
                Some(wf) => {
                  match wf.start {
                    Some(se) => if expr_hits_tainted(se) { hits = true }
                    None => ()
                  }
                  if !hits {
                    match wf.end {
                      Some(ee) => if expr_hits_tainted(ee) { hits = true }
                      None => ()
                    }
                  }
                }
                None => ()
              }
            }
            if hits {
              return true
            }
          }
          None =>
            if hits {
              tainted.set(comp.id, true)
              if comp.is_aggregation {
                return true
              }
            }
        }
      }
      Filter(pred) => if expr_hits_tainted(pred) { return true }
      Aggregate(part_cids, agg_cids) => {
        for cid in part_cids {
          if tainted.contains(cid) {
            return true
          }
        }
        for cid in agg_cids {
          if tainted.contains(cid) {
            return true
          }
        }
      }
      Join(_, _, cond, _) => if expr_hits_tainted(cond) { return true }
      Sort(next_sorts) =>
        for cs in next_sorts {
          if tainted.contains(cs.column) {
            return true
          }
        }
      Take(next_take) => {
        if !next_take.partition.is_empty() {
          for pcid in next_take.partition {
            if tainted.contains(pcid) {
              return true
            }
          }
          for cs in next_take.sort {
            if tainted.contains(cs.column) {
              return true
            }
          }
        }
        match next_take.range_start {
          Some(se) => if expr_hits_tainted(se) { return true }
          None => ()
        }
        match next_take.range_end {
          Some(ee) => if expr_hits_tainted(ee) { return true }
          None => ()
        }
      }
      Select(scids) =>
        for cid in scids {
          if tainted.contains(cid) {
            return true
          }
        }
      _ => ()
    }
  }
  false
}

///|
fn is_simple_take_projection(expr : @rq.Expr) -> Bool {
  match expr.kind {
    ColumnRef(_) | Literal(_) => true
    Binary(Add | Sub | Mul, left, right) =>
      is_simple_take_projection(left) && is_simple_take_projection(right)
    _ => false
  }
}

///|
/// Return `true` if any transform strictly between a non-NoOp `Take` at `take_idx`
/// and the terminal `Select` will trigger a CTE split that carries `order_by` into
/// the `Take` CTE's `SELECT` list (causing SQLite double window evaluation with `ORDER BY ... LIMIT`).
fn has_downstream_split_after_take(
  transforms : Array[@rq.Transform],
  take_idx : Int32,
  dialect : Dialect,
  span : @syntax.Span,
) -> Bool {
  let last_idx = transforms.length() - 1
  for ti in (take_idx + 1)..<last_idx {
    match transforms[ti] {
      Filter(_) | Sort(_) | Join(_, _, _, _) | Select(_) => return true
      Compute(comp) => if !comp.is_aggregation { return true }
      Take(t) =>
        if t.partition.is_empty() {
          return true
        } else {
          match eval_partition_take_range(t, dialect, span) {
            Ok(NoOp) => ()
            _ => return true
          }
        }
      Aggregate(_, _) => return false
      _ => return true
    }
  }
  false
}

///|
/// Unified SQLite/Generic guard deciding whether sorting by `eff_sorts` while
/// `!stage.window_computes.is_empty()` must split `stage` into a CTE first
/// (before setting `order_by` / `has_take`) to prevent duplicate window evaluation.
fn Planner::window_sort_needs_pre_split(
  self : Planner,
  stage : StageState,
  eff_sorts : Array[@rq.ColumnSort],
  transforms : Array[@rq.Transform],
  after_idx : Int32,
  open_after : Bool,
  is_real_take : Bool,
  take_idx : Int32,
  span : @syntax.Span,
) -> Bool {
  if stage.window_computes.is_empty() || eff_sorts.is_empty() {
    return false
  }
  let sort_uses : Map[Int32, Int32] = Map([])
  let sort_roots : Map[Int32, Int32] = Map([])
  for cs in eff_sorts {
    sort_roots.set(
      cs.column,
      sat_add_pos(sort_roots.get(cs.column).unwrap_or(0), 1),
    )
  }
  if count_stage_window_uses_batch(stage, self.dialect, sort_roots, sort_uses) {
    return true
  }
  if sort_uses.is_empty() {
    return false
  }
  if open_after || !stage.joins.is_empty() {
    return true
  }
  for _, cnt in sort_uses {
    if cnt >= 2 {
      return true
    }
  }
  if self.dialect == Sqlite {
    if self.sort_windows_used_downstream(
        stage, sort_uses, transforms, after_idx,
      ) {
      return true
    }
    if is_real_take &&
      has_downstream_split_after_take(transforms, take_idx, self.dialect, span) {
      return true
    }
  } else if is_real_take {
    for ti in after_idx..<transforms.length() {
      match transforms[ti] {
        Select(scids) => {
          let win_uses : Map[Int32, Int32] = Map([])
          let win_roots : Map[Int32, Int32] = Map([])
          let direct_proj : Map[Int32, Bool] = Map([])
          for scid in scids {
            direct_proj.set(scid, true)
            win_roots.set(
              scid,
              sat_add_pos(win_roots.get(scid).unwrap_or(0), 1),
            )
          }
          for cs in eff_sorts {
            if !direct_proj.contains(cs.column) {
              win_roots.set(
                cs.column,
                sat_add_pos(win_roots.get(cs.column).unwrap_or(0), 1),
              )
            }
          }
          if count_stage_window_uses_batch(
              stage,
              self.dialect,
              win_roots,
              win_uses,
            ) {
            return true
          }
          for wcid, _ in sort_uses {
            if win_uses.get(wcid).unwrap_or(0) >= 2 {
              return true
            }
          }
          break
        }
        _ => ()
      }
    }
  }
  false
}

///|
/// Check whether `expr` reuses any window computation in `stage` such that inlining it
/// in the same SQL stage would duplicate an `OVER (...)` evaluation:
/// - references a named `window_compute` (`w.name is Some(_)`), OR
/// - references a `stage_compute` that itself depends on a window, OR
/// - references an anonymous `window_compute` that is already referenced by a prior
///   `stage_compute` or appears `>= 2` times inside `expr`.
fn Planner::expr_reuses_window_compute(
  self : Planner,
  expr : @rq.Expr,
  stage : StageState,
) -> Bool {
  let _ = self
  if stage.window_computes.is_empty() {
    return false
  }
  let prior_refs : Map[Int32, Bool] = Map([])
  for _, sc in stage.stage_computes {
    let sc_refs : Array[Int32] = []
    let sc_seen : Map[Int32, Bool] = Map([])
    collect_expr_cids(sc.expr, sc_refs, sc_seen)
    for rcid in sc_refs {
      prior_refs.set(rcid, true)
    }
  }
  let counts : Map[Int32, Int32] = Map([])
  count_expr_cid_refs(expr, self.dialect, counts)
  for cid, cnt in counts {
    match stage.window_computes.get(cid) {
      Some(w) =>
        if w.name is Some(_) || cnt >= 2 || prior_refs.contains(cid) {
          return true
        }
      None =>
        if stage.stage_computes.contains(cid) && depends_on_window(stage, cid) {
          return true
        }
    }
  }
  false
}

///|
/// Check whether `expr` references any `cid` computed in `stage.stage_computes`.
fn Planner::expr_uses_stage_compute(
  self : Planner,
  expr : @rq.Expr,
  stage : StageState,
) -> Bool {
  let _ = self
  if stage.stage_computes.is_empty() {
    return false
  }
  let refs : Array[Int32] = []
  let seen : Map[Int32, Bool] = Map([])
  collect_expr_cids(expr, refs, seen)
  for cid in refs {
    if stage.stage_computes.contains(cid) {
      return true
    }
  }
  false
}

///|
/// Check whether `expr` references any `cid` computed in `stage.post_agg_computes`.
fn Planner::expr_uses_post_agg_compute(
  self : Planner,
  expr : @rq.Expr,
  stage : StageState,
) -> Bool {
  let _ = self
  if stage.post_agg_computes.is_empty() {
    return false
  }
  let refs : Array[Int32] = []
  let seen : Map[Int32, Bool] = Map([])
  collect_expr_cids(expr, refs, seen)
  for cid in refs {
    if stage.post_agg_computes.contains(cid) {
      return true
    }
  }
  false
}

///|
/// Return `true` when `stage` is a 0-key global aggregate whose projected `select_cids`
/// contain neither any SQL aggregate function call nor any raw `SString` (B4.2).
fn Planner::stage_needs_global_agg_wrapper(
  self : Planner,
  stage : StageState,
  select_cids : Array[Int32],
  span : @syntax.Span,
) -> Bool {
  if !stage.has_aggregate ||
    !stage.group_by.is_empty() ||
    select_cids.is_empty() {
    return false
  }
  let ctx = self.build_stage_expr_ctx(
    stage,
    select_cids,
    None,
    false,
    !stage.joins.is_empty(),
    true,
    false,
  )
  for cid in select_cids {
    if expr_contains_aggregate_or_sstring(
        { kind: ColumnRef(cid), span, },
        ctx.bindings,
        [],
      ) {
      return false
    }
  }
  true
}

///|
/// Finalize the current `StageState` as a CTE `table_k` before transform `split_idx`,
/// and return the fresh outer `StageState` reading `FROM table_k`.
/// - When `open_downstream` is `false` (CLOSED): projects ONLY `live_cids` (no `*`, zero shadowing!).
/// - When `open_downstream` is `true` (OPEN `*`):
///   - Without live window computations: projects ONLY the single live wildcard
///     inside the CTE and defers `stage_computes` to the outer stage!
///   - With live window computations (Case C): projects the single live wildcard plus
///     required live computes inside the CTE (downgrading base-column collisions and
///     non-final columns to `_expr_k`) and skips duplicate outer projection under `SELECT *`.
///   Rejects `>= 2` live wildcards across the CTE boundary (B3b) and multi-table open splits needing
///   non-wildcard columns from other joined tables.
/// - `carry_sort`: set `false` when splitting before `Aggregate` so pre-aggregate `sort` never leaks out.
fn Planner::split_stage_into_cte(
  self : Planner,
  stage : StageState,
  transforms : Array[@rq.Transform],
  split_idx : Int32,
  open_downstream : Bool,
  carry_sort : Bool,
  span : @syntax.Span,
) -> Result[StageState, SqlError] {
  let carried_sort : Array[@rq.ColumnSort] = if carry_sort {
    stage.order_by.copy()
  } else {
    []
  }
  let live_cids = self.collect_live_cids(transforms, split_idx, carried_sort)
  if open_downstream {
    // Open `*` split: find all live wildcard cids crossing this CTE boundary.
    let live_wc_cids : Array[Int32] = []
    for cid in live_cids {
      if self.is_wildcard_cid(cid) {
        live_wc_cids.push(cid)
      }
    }
    if live_wc_cids.is_empty() {
      for wc_cid, _ in stage.wildcard_cids {
        live_wc_cids.push(wc_cid)
      }
    }
    if live_wc_cids.length() >= 2 {
      return Err(
        SqlError::new(
          UnsupportedFeature,
          "cannot split a CTE projecting multiple table wildcards (`t1.*, t2.*`)",
          span,
          hint="close the schema with an explicit `select { ... }`",
        ),
      )
    }
    if live_wc_cids.is_empty() {
      return Err(
        SqlError::new(
          InvalidIr,
          "expected wildcard column in open-schema CTE split",
          span,
        ),
      )
    }
    let wc_cid = live_wc_cids[0]
    let wc_tref_id = match self.resolve_wildcard_tref_id(stage, wc_cid) {
      Some(tid) => tid
      None =>
        return Err(
          SqlError::new(
            InvalidIr,
            "wildcard cid \{wc_cid} has no owning table reference",
            span,
          ),
        )
    }
    let mut has_live_window = false
    if !stage.window_computes.is_empty() {
      for cid in live_cids {
        if !self.is_wildcard_cid(cid) && depends_on_window(stage, cid) {
          has_live_window = true
          break
        }
      }
    }
    if has_live_window {
      match
        self.check_open_select_no_dup_window_or_wc(
          stage, transforms, split_idx, span,
        ) {
        Ok(_) => ()
        Err(e) => return Err(e)
      }
      // Build open-CTE projection targets in `live_cids` order: the single wildcard
      // plus all live window/stage computes (preserving column order, e.g. `g6`, `win_reorder`).
      let open_targets : Array[Int32] = []
      let target_seen : Map[Int32, Bool] = Map([])
      let mut saw_wc = false
      for cid in live_cids {
        if cid == wc_cid {
          if !saw_wc {
            saw_wc = true
            target_seen.set(wc_cid, true)
            open_targets.push(wc_cid)
          }
        } else if stage.window_computes.contains(cid) ||
          stage.stage_computes.contains(cid) {
          if !target_seen.contains(cid) {
            target_seen.set(cid, true)
            open_targets.push(cid)
          }
        }
      }
      if !saw_wc {
        open_targets.insert(0, wc_cid)
      }
      let (raw_proj_cids, deferred_win_computes) = compute_closed_cte_window_split(
        stage,
        self.dialect,
        open_targets,
      )
      // Keep only `wc_cid` and materialized computes (never duplicate plain `TableColumn`s
      // already covered by `*` when shared-window splitting unwinds compute dependencies).
      let cte_proj_cids : Array[Int32] = []
      let materialized_cids : Map[Int32, Bool] = Map([])
      for cid in raw_proj_cids {
        if cid == wc_cid {
          cte_proj_cids.push(wc_cid)
        } else if stage.window_computes.contains(cid) ||
          stage.stage_computes.contains(cid) {
          if !materialized_cids.contains(cid) {
            materialized_cids.set(cid, true)
            cte_proj_cids.push(cid)
          }
        }
      }
      match
        self.check_open_multi_table_split_safe(
          stage, live_cids, wc_cid, wc_tref_id, materialized_cids, span,
        ) {
        Ok(_) => ()
        Err(e) => return Err(e)
      }
      let cte_name = match self.alloc_cte_name(span) {
        Ok(n) => n
        Err(e) => return Err(e)
      }
      let q_cte = match self.quote_ident(cte_name, span) {
        Ok(q) => q
        Err(e) => return Err(e)
      }
      // Always isolate every projected compute in an open-`*` CTE with `_expr_k`
      // (`force_alias_extra_singles = true`) so unreferenced same-name base-table
      // columns can never silently shadow outer `WHERE`/`ORDER BY`/`derive` bindings.
      let (cte_select, pos_cols, _) = match
        self.render_stage_select(
          stage,
          cte_proj_cids,
          stage.has_take,
          true,
          true,
          false,
          None,
          span,
        ) {
        Ok(triple) => triple
        Err(e) => return Err(e)
      }
      let was_mat = self.cte_needs_sqlite_materialized(
        stage, cte_proj_cids, span,
      )
      match self.push_cte(cte_name, Select(cte_select), was_mat, span) {
        Ok(_) => ()
        Err(e) => return Err(e)
      }
      let next_source_cols : Map[Int32, SourceColInfo] = Map([])
      for cid, info in stage.source_cols {
        let keep = if stage.joins.is_empty() {
          true
        } else {
          match info.owner_tref_id {
            Some(tid) =>
              resolve_inlined_tref_id(tid, stage.inlined_tref_map) == wc_tref_id
            None => false
          }
        }
        if keep {
          next_source_cols.set(cid, { ..info, table_qualifier: q_cte, })
        }
      }
      for idx in 0..<cte_proj_cids.length() {
        let cid = cte_proj_cids[idx]
        if cid == wc_cid {
          continue
        }
        match pos_cols[idx] {
          Some(pcol) => {
            let skip_wc = match self.query.column_meta(cid) {
              Some(meta) =>
                match meta.name {
                  Some(n) if !n.is_empty() => n == pcol.phys_name
                  _ => true
                }
              None => true
            }
            next_source_cols.set(cid, {
              phys_name: pcol.phys_name,
              table_qualifier: q_cte,
              skip_when_wildcard_selected: skip_wc,
              owner_tref_id: Some(wc_tref_id),
              lost_affinity: pcol.lost_affinity,
              affinity_prov: pcol.affinity_prov,
              collation_prov: pcol.collation_prov,
            })
          }
          None =>
            return Err(
              SqlError::new(
                InvalidIr,
                "missing physical CTE column name for live cid \{cid}",
                span,
              ),
            )
        }
      }
      let next_active_tref_quals : Map[Int32, String] = Map([])
      if stage.joins.is_empty() {
        for id, _ in stage.active_tref_quals {
          next_active_tref_quals.set(id, q_cte)
        }
      } else {
        next_active_tref_quals.set(wc_tref_id, q_cte)
      }
      let next_inlined_map : Map[Int32, Int32] = Map([])
      for k, v in stage.inlined_tref_map {
        next_inlined_map.set(k, v)
      }
      let next_inlined_remapped : Map[Int32, Bool] = Map([])
      for k, v in stage.inlined_remapped_cids {
        next_inlined_remapped.set(k, v)
      }
      let next_wcs : Map[Int32, Int32] = Map([])
      let next_setop_wcs : Map[Int32, Int32] = Map([])
      if stage.joins.is_empty() {
        for cid, tid in stage.wildcard_cids {
          next_wcs.set(cid, tid)
        }
        for cid, tid in stage.setop_wc_owners {
          next_setop_wcs.set(cid, tid)
        }
      } else {
        next_wcs.set(wc_cid, wc_tref_id)
        match stage.setop_wc_owners.get(wc_cid) {
          Some(tid) => next_setop_wcs.set(wc_cid, tid)
          None => ()
        }
      }
      let next_computes : Map[Int32, @rq.Compute] = Map([])
      for cid, comp in deferred_win_computes {
        next_computes.set(cid, comp)
      }
      for cid, comp in stage.stage_computes {
        if !materialized_cids.contains(cid) &&
          !next_computes.contains(cid) &&
          !depends_on_window(stage, cid) {
          next_computes.set(cid, comp)
        }
      }
      let next_wc_extra : Map[Int32, Bool] = Map([])
      if stage.joins.is_empty() {
        for tid, v in stage.wildcard_has_extra_cols {
          next_wc_extra.set(tid, v)
        }
      } else if stage.wildcard_has_extra_cols.contains(wc_tref_id) {
        next_wc_extra.set(wc_tref_id, true)
      }
      if cte_proj_cids.length() > 1 {
        next_wc_extra.set(wc_tref_id, true)
      }
      return Ok(
        StageState::new_from_cte(
          cte_name,
          q_cte,
          next_source_cols,
          next_active_tref_quals,
          next_inlined_map,
          next_inlined_remapped,
          next_wcs,
          next_computes,
          carried_sort,
          setop_wc_owners=next_setop_wcs,
          inlined_setop_trefs=stage.inlined_setop_trefs,
          unmat_sstring_source=classify_stage_cte_unmat_sstring(
            stage, cte_proj_cids, was_mat, span,
          ),
          wildcard_has_extra_cols=next_wc_extra,
        ),
      )
    }
    // On multi-table stages, transitively verify no non-materialized live column or deferred
    // compute chain depends on a joined table other than `wc_tref_id`.
    match
      self.check_open_multi_table_split_safe(
        stage,
        live_cids,
        wc_cid,
        wc_tref_id,
        Map([]),
        span,
      ) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
    let cte_name = match self.alloc_cte_name(span) {
      Ok(n) => n
      Err(e) => return Err(e)
    }
    let q_cte = match self.quote_ident(cte_name, span) {
      Ok(q) => q
      Err(e) => return Err(e)
    }
    let (cte_select, _, _) = match
      self.render_stage_select(
        stage,
        [wc_cid],
        stage.has_take,
        true,
        false,
        false,
        None,
        span,
      ) {
      Ok(triple) => triple
      Err(e) => return Err(e)
    }
    let was_mat = self.cte_needs_sqlite_materialized(stage, [wc_cid], span)
    match self.push_cte(cte_name, Select(cte_select), was_mat, span) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
    let next_source_cols : Map[Int32, SourceColInfo] = Map([])
    for cid, info in stage.source_cols {
      let keep = if stage.joins.is_empty() {
        true
      } else {
        match info.owner_tref_id {
          Some(tid) =>
            resolve_inlined_tref_id(tid, stage.inlined_tref_map) == wc_tref_id
          None => false
        }
      }
      if keep {
        next_source_cols.set(cid, { ..info, table_qualifier: q_cte, })
      }
    }
    let next_active_tref_quals : Map[Int32, String] = Map([])
    if stage.joins.is_empty() {
      for id, _ in stage.active_tref_quals {
        next_active_tref_quals.set(id, q_cte)
      }
    } else {
      next_active_tref_quals.set(wc_tref_id, q_cte)
    }
    let next_inlined_map : Map[Int32, Int32] = Map([])
    for k, v in stage.inlined_tref_map {
      next_inlined_map.set(k, v)
    }
    let next_inlined_remapped : Map[Int32, Bool] = Map([])
    for k, v in stage.inlined_remapped_cids {
      next_inlined_remapped.set(k, v)
    }
    let next_wcs : Map[Int32, Int32] = Map([])
    let next_setop_wcs : Map[Int32, Int32] = Map([])
    if stage.joins.is_empty() {
      for cid, tid in stage.wildcard_cids {
        next_wcs.set(cid, tid)
      }
      for cid, tid in stage.setop_wc_owners {
        next_setop_wcs.set(cid, tid)
      }
    } else {
      next_wcs.set(wc_cid, wc_tref_id)
      match stage.setop_wc_owners.get(wc_cid) {
        Some(tid) => next_setop_wcs.set(wc_cid, tid)
        None => ()
      }
    }
    let next_computes : Map[Int32, @rq.Compute] = Map([])
    for cid, comp in stage.stage_computes {
      if !depends_on_window(stage, cid) {
        next_computes.set(cid, comp)
      }
    }
    let next_wc_extra : Map[Int32, Bool] = Map([])
    if stage.joins.is_empty() {
      for tid, v in stage.wildcard_has_extra_cols {
        next_wc_extra.set(tid, v)
      }
    } else if stage.wildcard_has_extra_cols.contains(wc_tref_id) {
      next_wc_extra.set(wc_tref_id, true)
    }
    return Ok(
      StageState::new_from_cte(
        cte_name,
        q_cte,
        next_source_cols,
        next_active_tref_quals,
        next_inlined_map,
        next_inlined_remapped,
        next_wcs,
        next_computes,
        carried_sort,
        setop_wc_owners=next_setop_wcs,
        inlined_setop_trefs=stage.inlined_setop_trefs,
        unmat_sstring_source=classify_stage_cte_unmat_sstring(
          stage,
          [wc_cid],
          was_mat,
          span,
        ),
        wildcard_has_extra_cols=next_wc_extra,
      ),
    )
  }
  // Closed split: `live_cids` may be empty (e.g. `take 5 | aggregate { count this }`),
  // in which case `render_stage_select` emits a dummy `1 AS _expr_k` (or `COUNT(*) AS _expr_k`).
  let (cte_proj_cids, next_deferred_computes) = compute_closed_cte_window_split(
    stage,
    self.dialect,
    live_cids,
  )
  let cte_name = match self.alloc_cte_name(span) {
    Ok(n) => n
    Err(e) => return Err(e)
  }
  let q_cte = match self.quote_ident(cte_name, span) {
    Ok(q) => q
    Err(e) => return Err(e)
  }
  let (cte_select, pos_cols, _) = match
    self.render_stage_select(
      stage,
      cte_proj_cids,
      stage.has_take,
      true,
      false,
      true,
      None,
      span,
    ) {
    Ok(triple) => triple
    Err(e) => return Err(e)
  }
  let was_mat = self.cte_needs_sqlite_materialized(stage, cte_proj_cids, span)
  match self.push_cte(cte_name, Select(cte_select), was_mat, span) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let next_source_cols : Map[Int32, SourceColInfo] = Map([])
  for i in 0..<cte_proj_cids.length() {
    let cid = cte_proj_cids[i]
    match pos_cols[i] {
      Some(pcol) =>
        next_source_cols.set(cid, {
          phys_name: pcol.phys_name,
          table_qualifier: q_cte,
          skip_when_wildcard_selected: false,
          owner_tref_id: None,
          lost_affinity: pcol.lost_affinity,
          affinity_prov: pcol.affinity_prov,
          collation_prov: pcol.collation_prov,
        })
      None =>
        return Err(
          SqlError::new(
            InvalidIr,
            "missing physical CTE column name for live cid \{cid}",
            span,
          ),
        )
    }
  }
  Ok(
    StageState::new_from_cte(
      cte_name,
      q_cte,
      next_source_cols,
      Map([]),
      Map([]),
      Map([]),
      Map([]),
      next_deferred_computes,
      carried_sort,
      inlined_setop_trefs=stage.inlined_setop_trefs,
      unmat_sstring_source=classify_stage_cte_unmat_sstring(
        stage, cte_proj_cids, was_mat, span,
      ),
    ),
  )
}

///|
/// Handle an intermediate non-final `Transform::Select(mid_cids)` by splitting a CTE.
fn Planner::split_intermediate_select(
  self : Planner,
  stage : StageState,
  mid_cids : Array[Int32],
  transforms : Array[@rq.Transform],
  sel_idx : Int32,
  span : @syntax.Span,
) -> Result[StageState, SqlError] {
  let mid_wc_cids : Array[Int32] = []
  for cid in mid_cids {
    if self.is_wildcard_cid(cid) {
      mid_wc_cids.push(cid)
    }
  }
  if mid_wc_cids.length() >= 2 {
    return Err(
      SqlError::new(
        UnsupportedFeature,
        "cannot split an intermediate CTE projecting multiple table wildcards (`t1.*, t2.*`)",
        span,
        hint="close the schema with an explicit `select { ... }`",
      ),
    )
  }
  let mid_has_wc = !mid_wc_cids.is_empty()
  let open_after = self.stage_has_live_wildcard_before(
    transforms,
    sel_idx + 1,
    stage.order_by,
  )
  if mid_has_wc && open_after {
    // Open intermediate Select: split using open `*` CTE if Take or window_computes is present, else project `*` and carry computes.
    if stage.has_take ||
      !stage.window_computes.is_empty() ||
      !stage.distinct_on.is_empty() ||
      !stage.qualifies.is_empty() {
      return self.split_stage_into_cte(
        stage,
        transforms,
        sel_idx + 1,
        true,
        true,
        span,
      )
    }
    let wc_cid = mid_wc_cids[0]
    let wc_tref_id = match self.resolve_wildcard_tref_id(stage, wc_cid) {
      Some(tid) => tid
      None =>
        return Err(
          SqlError::new(
            InvalidIr,
            "wildcard cid \{wc_cid} has no owning table reference",
            span,
          ),
        )
    }
    let check_roots : Array[Int32] = mid_cids.copy()
    for cs in stage.order_by {
      check_roots.push(cs.column)
    }
    match
      self.check_open_multi_table_split_safe(
        stage,
        check_roots,
        wc_cid,
        wc_tref_id,
        Map([]),
        span,
      ) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
    let cte_name = match self.alloc_cte_name(span) {
      Ok(n) => n
      Err(e) => return Err(e)
    }
    let q_cte = match self.quote_ident(cte_name, span) {
      Ok(q) => q
      Err(e) => return Err(e)
    }
    let (cte_select, _, _) = match
      self.render_stage_select(
        stage,
        [wc_cid],
        false,
        true,
        false,
        false,
        None,
        span,
      ) {
      Ok(triple) => triple
      Err(e) => return Err(e)
    }
    let was_mat = self.cte_needs_sqlite_materialized(stage, [wc_cid], span)
    match self.push_cte(cte_name, Select(cte_select), was_mat, span) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
    let next_computes : Map[Int32, @rq.Compute] = Map([])
    for cid, comp in stage.stage_computes {
      next_computes.set(cid, comp)
    }
    let next_source_cols : Map[Int32, SourceColInfo] = Map([])
    for cid, info in stage.source_cols {
      let keep = if stage.joins.is_empty() {
        true
      } else {
        match info.owner_tref_id {
          Some(tid) =>
            resolve_inlined_tref_id(tid, stage.inlined_tref_map) == wc_tref_id
          None => false
        }
      }
      if keep {
        next_source_cols.set(cid, { ..info, table_qualifier: q_cte, })
      }
    }
    let next_active_tref_quals : Map[Int32, String] = Map([])
    if stage.joins.is_empty() {
      for id, _ in stage.active_tref_quals {
        next_active_tref_quals.set(id, q_cte)
      }
    } else {
      next_active_tref_quals.set(wc_tref_id, q_cte)
    }
    let next_inlined_map : Map[Int32, Int32] = Map([])
    for k, v in stage.inlined_tref_map {
      next_inlined_map.set(k, v)
    }
    let next_inlined_remapped : Map[Int32, Bool] = Map([])
    for k, v in stage.inlined_remapped_cids {
      next_inlined_remapped.set(k, v)
    }
    let next_wcs : Map[Int32, Int32] = Map([])
    let next_setop_wcs : Map[Int32, Int32] = Map([])
    if stage.joins.is_empty() {
      for cid, tid in stage.wildcard_cids {
        next_wcs.set(cid, tid)
      }
      for cid, tid in stage.setop_wc_owners {
        next_setop_wcs.set(cid, tid)
      }
    } else {
      next_wcs.set(wc_cid, wc_tref_id)
      match stage.setop_wc_owners.get(wc_cid) {
        Some(tid) => next_setop_wcs.set(wc_cid, tid)
        None => ()
      }
    }
    return Ok(
      StageState::new_from_cte(
        cte_name,
        q_cte,
        next_source_cols,
        next_active_tref_quals,
        next_inlined_map,
        next_inlined_remapped,
        next_wcs,
        next_computes,
        stage.order_by.copy(),
        setop_wc_owners=next_setop_wcs,
        inlined_setop_trefs=stage.inlined_setop_trefs,
        unmat_sstring_source=classify_stage_cte_unmat_sstring(
          stage,
          [wc_cid],
          was_mat,
          span,
        ),
      ),
    )
  }
  if mid_has_wc && !open_after {
    // Open intermediate Select followed by a CLOSED downstream consumer:
    // never emit `SELECT *, ... AS _expr_0` (which collides with an unreferenced base
    // column named `_expr_0` on SQLite); instead verify every downstream live cid is
    // exposed by `mid_cids` (directly or via `wc_tref_id`) and emit a closed CTE
    // projecting ONLY the concrete downstream live cids.
    let wc_cid = mid_wc_cids[0]
    let wc_tref_id = match self.resolve_wildcard_tref_id(stage, wc_cid) {
      Some(tid) => tid
      None =>
        return Err(
          SqlError::new(
            InvalidIr,
            "wildcard cid \{wc_cid} has no owning table reference",
            span,
          ),
        )
    }
    let allowed_mid : Map[Int32, Bool] = Map([])
    for cid in mid_cids {
      allowed_mid.set(cid, true)
    }
    for cs in stage.order_by {
      allowed_mid.set(cs.column, true)
    }
    let live_after = self.collect_live_cids(
      transforms,
      sel_idx + 1,
      stage.order_by,
    )
    for lcid in live_after {
      if allowed_mid.contains(lcid) {
        continue
      }
      let covered_by_wc = match self.lookup_stage_source_col(stage, lcid) {
        Some(info) =>
          match info.owner_tref_id {
            Some(tid) =>
              resolve_inlined_tref_id(tid, stage.inlined_tref_map) == wc_tref_id
            None => false
          }
        None =>
          match self.query.column_meta(lcid) {
            Some(meta) =>
              match meta.origin {
                TableColumn(_, tid, _) =>
                  resolve_inlined_tref_id(tid, stage.inlined_tref_map) ==
                  wc_tref_id
                _ => false
              }
            None => false
          }
      }
      if !covered_by_wc {
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "cannot narrow an open intermediate `Select` to a closed CTE because downstream references column cid \{lcid} outside the projected schema",
            span,
            hint="close the schema with an explicit `select { ... }`",
          ),
        )
      }
    }
    return self.split_stage_into_cte(
      stage,
      transforms,
      sel_idx + 1,
      false,
      true,
      span,
    )
  }
  // Closed intermediate Select (`mid_has_wc == false`):
  // project `mid_cids` plus any carried sort cids not already included, splitting out
  // shared anonymous windows via `compute_closed_cte_window_split` so every `OVER (...)` runs once.
  let proj_cids : Array[Int32] = []
  let seen : Map[Int32, Bool] = Map([])
  for cid in mid_cids {
    if !seen.contains(cid) {
      seen.set(cid, true)
      proj_cids.push(cid)
    }
  }
  for cs in stage.order_by {
    if !seen.contains(cs.column) {
      seen.set(cs.column, true)
      proj_cids.push(cs.column)
    }
  }
  let (cte_proj_cids, next_deferred_computes) = compute_closed_cte_window_split(
    stage,
    self.dialect,
    proj_cids,
  )
  let cte_name = match self.alloc_cte_name(span) {
    Ok(n) => n
    Err(e) => return Err(e)
  }
  let q_cte = match self.quote_ident(cte_name, span) {
    Ok(q) => q
    Err(e) => return Err(e)
  }
  let (cte_select, pos_cols, _) = match
    self.render_stage_select(
      stage,
      cte_proj_cids,
      stage.has_take,
      true,
      false,
      true,
      None,
      span,
    ) {
    Ok(triple) => triple
    Err(e) => return Err(e)
  }
  let was_mat = self.cte_needs_sqlite_materialized(stage, cte_proj_cids, span)
  match self.push_cte(cte_name, Select(cte_select), was_mat, span) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let next_source_cols : Map[Int32, SourceColInfo] = Map([])
  for i in 0..<cte_proj_cids.length() {
    let cid = cte_proj_cids[i]
    match pos_cols[i] {
      Some(pcol) =>
        next_source_cols.set(cid, {
          phys_name: pcol.phys_name,
          table_qualifier: q_cte,
          skip_when_wildcard_selected: false,
          owner_tref_id: None,
          lost_affinity: pcol.lost_affinity,
          affinity_prov: pcol.affinity_prov,
          collation_prov: pcol.collation_prov,
        })
      None => ()
    }
  }
  Ok(
    StageState::new_from_cte(
      cte_name,
      q_cte,
      next_source_cols,
      Map([]),
      Map([]),
      Map([]),
      Map([]),
      next_deferred_computes,
      stage.order_by.copy(),
      inlined_setop_trefs=stage.inlined_setop_trefs,
      unmat_sstring_source=classify_stage_cte_unmat_sstring(
        stage, cte_proj_cids, was_mat, span,
      ),
    ),
  )
}

///|
/// Render a single stage (`SELECT` / `FROM` / `JOIN` / `WHERE` / `GROUP BY` / `HAVING` / `ORDER BY` / `LIMIT`),
/// enforcing:
/// - Multi-table source qualification & `TableWildcard(q_alias)` (`q_alias.*`)
/// - B3b multi-wildcard CTE rejection (`is_cte && wc_count >= 2`)
/// - `TableDecl` wildcard deduplication (skipping unmodified columns already covered by `*`)
/// - Unique non-empty CTE column names (`_expr_N` for anonymous or colliding columns)
/// - B4.2 global aggregate guard (`COUNT(*) AS _expr_k` when `append_global_agg_guard == true`)
/// - B5 `GROUP BY` integer constant `CAST` guard
/// - B1/B2 Alias Capture protection across `GROUP BY`, `HAVING`, and `ORDER BY` (and disabling
///   bare output-alias reuse in `ORDER BY` on multi-table `JOIN` stages)

///|
/// Collect direct dialect-weighted `ColumnRef(cid)` occurrences within `expr` (without
/// expanding in-stage computes) into `direct_weights`, returning `true` iff any raw
/// `SString` appears directly in `expr`.
fn collect_direct_stage_source_weights(
  dialect : Dialect,
  expr : @rq.Expr,
  weight : Int32,
  direct_weights : Map[Int32, Int32],
) -> Bool {
  if weight <= 0 {
    return false
  }
  match expr.kind {
    ColumnRef(cid) => {
      direct_weights.set(
        cid,
        sat_add_pos(direct_weights.get(cid).unwrap_or(0), weight),
      )
      false
    }
    SString(parts) => {
      for p in parts {
        match p {
          Expr(e, _) => {
            let _ = collect_direct_stage_source_weights(
              dialect, e, weight, direct_weights,
            )
          }
          Literal(_) => ()
        }
      }
      true
    }
    Unary(Not, inner) => {
      let eff_w = if dialect_lacks_bool_expr(dialect) {
        sat_mul_pos(weight, 2)
      } else {
        weight
      }
      collect_direct_stage_source_weights(dialect, inner, eff_w, direct_weights)
    }
    Unary(_, inner) | Cast(inner, _) =>
      collect_direct_stage_source_weights(
        dialect, inner, weight, direct_weights,
      )
    Binary(op, l, r) =>
      match op {
        DivInt if dialect == Ansi => {
          let w3 = sat_mul_pos(weight, 3)
          let a = collect_direct_stage_source_weights(
            dialect, l, w3, direct_weights,
          )
          let b = collect_direct_stage_source_weights(
            dialect, r, w3, direct_weights,
          )
          a || b
        }
        RegexSearch if dialect == Snowflake =>
          match r.kind {
            Literal(String(_)) | Literal(RawString(_)) =>
              collect_direct_stage_source_weights(
                dialect, l, weight, direct_weights,
              )
            _ => {
              let a = collect_direct_stage_source_weights(
                dialect,
                l,
                sat_mul_pos(weight, 2),
                direct_weights,
              )
              let b = collect_direct_stage_source_weights(
                dialect,
                r,
                sat_mul_pos(weight, 3),
                direct_weights,
              )
              a || b
            }
          }
        _ => {
          let a = collect_direct_stage_source_weights(
            dialect, l, weight, direct_weights,
          )
          let b = collect_direct_stage_source_weights(
            dialect, r, weight, direct_weights,
          )
          a || b
        }
      }
    BuiltinCall(name, args) =>
      match (name, dialect, args) {
        ("std.any" | "std.every", Mssql | Oracle, [x]) =>
          collect_direct_stage_source_weights(
            dialect,
            x,
            sat_mul_pos(weight, 2),
            direct_weights,
          )
        ("std.regex", Snowflake, [text, pat]) =>
          match pat.kind {
            Literal(String(_)) | Literal(RawString(_)) =>
              collect_direct_stage_source_weights(
                dialect, text, weight, direct_weights,
              )
            _ => {
              let a = collect_direct_stage_source_weights(
                dialect,
                text,
                sat_mul_pos(weight, 2),
                direct_weights,
              )
              let b = collect_direct_stage_source_weights(
                dialect,
                pat,
                sat_mul_pos(weight, 3),
                direct_weights,
              )
              a || b
            }
          }
        ("std.text.contains", Mssql, [sub, col]) =>
          match sub.kind {
            Literal(String(_)) | Literal(RawString(_)) =>
              collect_direct_stage_source_weights(
                dialect, col, weight, direct_weights,
              )
            _ => {
              let a = collect_direct_stage_source_weights(
                dialect,
                sub,
                sat_mul_pos(weight, 2),
                direct_weights,
              )
              let b = collect_direct_stage_source_weights(
                dialect,
                col,
                sat_mul_pos(weight, 2),
                direct_weights,
              )
              a || b
            }
          }
        (
          "std.text.starts_with",
          Generic
          | Ansi
          | Mysql
          | Mssql
          | Oracle
          | Redshift,
          [prefix, col],
        ) => {
          let a = collect_direct_stage_source_weights(
            dialect,
            prefix,
            sat_mul_pos(weight, 2),
            direct_weights,
          )
          let b = collect_direct_stage_source_weights(
            dialect, col, weight, direct_weights,
          )
          a || b
        }
        (
          "std.text.starts_with",
          Sqlite
          | Postgres
          | Duckdb
          | Clickhouse
          | Bigquery
          | Snowflake
          | Glaredb,
          [prefix, col],
        ) => {
          let a = collect_direct_stage_source_weights(
            dialect, prefix, weight, direct_weights,
          )
          let b = collect_direct_stage_source_weights(
            dialect, col, weight, direct_weights,
          )
          a || b
        }
        ("std.text.ends_with", Generic | Ansi | Oracle, [suffix, col]) => {
          let a = collect_direct_stage_source_weights(
            dialect,
            suffix,
            sat_mul_pos(weight, 4),
            direct_weights,
          )
          let b = collect_direct_stage_source_weights(
            dialect,
            col,
            sat_mul_pos(weight, 3),
            direct_weights,
          )
          a || b
        }
        (
          "std.text.ends_with",
          Postgres
          | Mysql
          | Mssql
          | Redshift
          | Glaredb,
          [suffix, col],
        ) => {
          let a = collect_direct_stage_source_weights(
            dialect,
            suffix,
            sat_mul_pos(weight, 2),
            direct_weights,
          )
          let b = collect_direct_stage_source_weights(
            dialect, col, weight, direct_weights,
          )
          a || b
        }
        (
          "std.text.ends_with",
          Duckdb
          | Clickhouse
          | Bigquery
          | Snowflake,
          [suffix, col],
        ) => {
          let a = collect_direct_stage_source_weights(
            dialect, suffix, weight, direct_weights,
          )
          let b = collect_direct_stage_source_weights(
            dialect, col, weight, direct_weights,
          )
          a || b
        }
        ("std.text.ends_with", Sqlite, [suffix, col]) =>
          match suffix.kind {
            Literal(String(_)) | Literal(RawString(_)) =>
              collect_direct_stage_source_weights(
                dialect, col, weight, direct_weights,
              )
            _ => {
              let a = collect_direct_stage_source_weights(
                dialect,
                suffix,
                sat_mul_pos(weight, 3),
                direct_weights,
              )
              let b = collect_direct_stage_source_weights(
                dialect,
                col,
                sat_mul_pos(weight, 3),
                direct_weights,
              )
              a || b
            }
          }
        _ => {
          let mut any_ss = false
          for a in args {
            if collect_direct_stage_source_weights(
                dialect, a, weight, direct_weights,
              ) {
              any_ss = true
            }
          }
          any_ss
        }
      }
    Array(args) => {
      let mut any_ss = false
      for a in args {
        if collect_direct_stage_source_weights(
            dialect, a, weight, direct_weights,
          ) {
          any_ss = true
        }
      }
      any_ss
    }
    Case(branches, otherwise) => {
      let mut any_ss = false
      for br in branches {
        let (c, v) = br
        if collect_direct_stage_source_weights(
            dialect, c, weight, direct_weights,
          ) {
          any_ss = true
        }
        if collect_direct_stage_source_weights(
            dialect, v, weight, direct_weights,
          ) {
          any_ss = true
        }
      }
      match otherwise {
        Some(o) =>
          if collect_direct_stage_source_weights(
              dialect, o, weight, direct_weights,
            ) {
            any_ss = true
          }
        None => ()
      }
      any_ss
    }
    FString(parts) => {
      let mut any_ss = false
      for p in parts {
        match p {
          Expr(e, _) =>
            if collect_direct_stage_source_weights(
                dialect, e, weight, direct_weights,
              ) {
              any_ss = true
            }
          Literal(_) => ()
        }
      }
      any_ss
    }
    Range(s_opt, e_opt) => {
      let mut any_ss = false
      match s_opt {
        Some(s) =>
          if collect_direct_stage_source_weights(
              dialect, s, weight, direct_weights,
            ) {
            any_ss = true
          }
        None => ()
      }
      match e_opt {
        Some(e) =>
          if collect_direct_stage_source_weights(
              dialect, e, weight, direct_weights,
            ) {
            any_ss = true
          }
        None => ()
      }
      any_ss
    }
    Literal(_) | Param(_) => false
  }
}

///|
fn lookup_any_stage_compute(stage : StageState, cid : Int32) -> @rq.Compute? {
  match stage.post_agg_computes.get(cid) {
    Some(c) => Some(c)
    None =>
      match stage.agg_computes.get(cid) {
        Some(c) => Some(c)
        None =>
          match stage.window_computes.get(cid) {
            Some(c) => Some(c)
            None => stage.stage_computes.get(cid)
          }
      }
  }
}

///|
/// Linear O(V + E) reverse-post-order propagation of dialect-weighted source column counts
/// across all four in-stage compute maps (including window `partition`/`sort` references).
/// Returns `true` if any reachable compute contains a raw `SString` OR if a compute cycle
/// is detected (failing safe so callers emit a materialization barrier).
fn propagate_stage_source_refs(
  stage : StageState,
  dialect : Dialect,
  root_weights : Map[Int32, Int32],
  counts : Map[Int32, Int32],
) -> Bool {
  let state : Map[Int32, Int32] = Map([]) // 1 = visiting, 2 = done
  let adj : Map[Int32, Map[Int32, Int32]] = Map([])
  let post_order : Array[Int32] = []
  let mut any_ss = false
  let dfs_stack : Array[(Int32, Bool)] = []
  for rcid, rw in root_weights {
    if rw > 0 {
      dfs_stack.push((rcid, false))
    }
  }
  while !dfs_stack.is_empty() {
    match dfs_stack.pop() {
      None => break
      Some((cid, is_exit)) =>
        if is_exit {
          if state.get(cid) == Some(1) {
            state.set(cid, 2)
            post_order.push(cid)
          }
        } else {
          match state.get(cid) {
            Some(1) => return true
            Some(2) => continue
            _ => ()
          }
          if lookup_any_stage_compute(stage, cid) is Some(comp) {
            state.set(cid, 1)
            let child_weights : Map[Int32, Int32] = Map([])
            if collect_direct_stage_source_weights(
                dialect,
                comp.expr,
                1,
                child_weights,
              ) {
              any_ss = true
            }
            match comp.window {
              Some(win) => {
                for pcid in win.partition {
                  child_weights.set(
                    pcid,
                    sat_add_pos(child_weights.get(pcid).unwrap_or(0), 1),
                  )
                }
                for cs in win.sort {
                  child_weights.set(
                    cs.column,
                    sat_add_pos(child_weights.get(cs.column).unwrap_or(0), 1),
                  )
                }
              }
              None => ()
            }
            adj.set(cid, child_weights)
            dfs_stack.push((cid, true))
            for rcid, _ in child_weights {
              dfs_stack.push((rcid, false))
            }
          }
        }
    }
  }
  let acc : Map[Int32, Int32] = Map([])
  for rcid, rw in root_weights {
    if rw <= 0 {
      continue
    }
    if adj.contains(rcid) {
      acc.set(rcid, sat_add_pos(acc.get(rcid).unwrap_or(0), rw))
    } else {
      counts.set(rcid, sat_add_pos(counts.get(rcid).unwrap_or(0), rw))
    }
  }
  let mut idx = post_order.length() - 1
  while idx >= 0 {
    let cid = post_order[idx]
    idx -= 1
    let w = acc.get(cid).unwrap_or(0)
    if w > 0 {
      match adj.get(cid) {
        Some(child_weights) =>
          for rcid, mult in child_weights {
            let nw = sat_mul_pos(w, mult)
            if adj.contains(rcid) {
              acc.set(rcid, sat_add_pos(acc.get(rcid).unwrap_or(0), nw))
            } else {
              counts.set(rcid, sat_add_pos(counts.get(rcid).unwrap_or(0), nw))
            }
          }
        None => ()
      }
    }
  }
  any_ss
}

///|
/// Return `true` when `stage` reads from a flattenable unmaterialized SQLite `SString` CTE and
/// references any source column `>= 2` weighted times (across `SELECT`, `WHERE`, `GROUP BY`,
/// `HAVING`, `ORDER BY`, dynamic `ends_with`, or windows), combines `*` with filtering/sorting/
/// extra columns, or embeds raw `SString` expressions that could reference the source column.
fn Planner::stage_needs_unmat_sstring_source_barrier(
  self : Planner,
  stage : StageState,
  select_cids : Array[Int32],
  emit_order_by : Bool,
  span : @syntax.Span,
) -> Bool {
  let _ = span
  if self.dialect != Sqlite ||
    stage.unmat_sstring_source != FlattenableUnmatSString ||
    !stage.joins.is_empty() {
    return false
  }
  let counts : Map[Int32, Int32] = Map([])
  let root_weights : Map[Int32, Int32] = Map([])
  let mut has_wc = false
  let mut has_ss = false
  for cid in select_cids {
    if self.is_wildcard_cid(cid) {
      has_wc = true
    } else {
      root_weights.set(cid, sat_add_pos(root_weights.get(cid).unwrap_or(0), 1))
    }
  }
  for pred in stage.wheres {
    if collect_direct_stage_source_weights(self.dialect, pred, 1, root_weights) {
      has_ss = true
    }
  }
  for pred in stage.havings {
    if collect_direct_stage_source_weights(self.dialect, pred, 1, root_weights) {
      has_ss = true
    }
  }
  for gcid in stage.group_by {
    root_weights.set(gcid, sat_add_pos(root_weights.get(gcid).unwrap_or(0), 1))
  }
  if emit_order_by {
    for cs in stage.order_by {
      root_weights.set(
        cs.column,
        sat_add_pos(root_weights.get(cs.column).unwrap_or(0), 1),
      )
    }
  }
  if propagate_stage_source_refs(stage, self.dialect, root_weights, counts) {
    has_ss = true
  }
  if has_ss {
    return true
  }
  if has_wc &&
    (
      !stage.wheres.is_empty() ||
      !stage.havings.is_empty() ||
      !stage.group_by.is_empty() ||
      (emit_order_by && !stage.order_by.is_empty()) ||
      select_cids.length() > 1 ||
      !stage.window_computes.is_empty()
    ) {
    return true
  }
  for _, cnt in counts {
    if cnt >= 2 {
      return true
    }
  }
  false
}

///|
/// Emit a branch-local `AS MATERIALIZED (SELECT * FROM <stage.from_sql>)` CTE so SQLite
/// evaluates an upstream unmaterialized `SString` CTE at most once per row without mutating
/// the shared `TableDecl` cache.
fn Planner::pin_unmat_sstring_source(
  self : Planner,
  stage : StageState,
  span : @syntax.Span,
) -> Result[StageState, SqlError] {
  let old_from = stage.from_sql
  let mat_cte = match self.alloc_cte_name(span) {
    Ok(n) => n
    Err(e) => return Err(e)
  }
  let q_mat = match self.quote_ident(mat_cte, span) {
    Ok(q) => q
    Err(e) => return Err(e)
  }
  match
    self.push_cte(
      mat_cte,
      Select({
        distinct_on: [],
        items: [Wildcard],
        from: Some(old_from),
        joins: [],
        wheres: [],
        group_by: [],
        havings: [],
        qualifies: [],
        order_by: [],
        pagination: NoPagination,
      }),
      true,
      span,
    ) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let next_used : Map[String, Bool] = Map([])
  for k_name, v_bool in stage.used_stage_aliases {
    next_used.set(k_name, v_bool)
  }
  next_used.set(ascii_to_lower(mat_cte), true)
  let next_active_quals : Map[Int32, String] = Map([])
  for tid, q in stage.active_tref_quals {
    if q == old_from {
      next_active_quals.set(tid, q_mat)
    } else {
      next_active_quals.set(tid, q)
    }
  }
  let next_src : Map[Int32, SourceColInfo] = Map([])
  for cid, info in stage.source_cols {
    if info.table_qualifier == old_from {
      next_src.set(cid, { ..info, table_qualifier: q_mat, })
    } else {
      next_src.set(cid, info)
    }
  }
  stage.unmat_sstring_source = NoUnmatSString
  Ok({
    ..stage,
    from_sql: q_mat,
    used_stage_aliases: next_used,
    active_tref_quals: next_active_quals,
    source_cols: next_src,
    unmat_sstring_source: NoUnmatSString,
  })
}

///|
fn Planner::maybe_pin_unmat_sstring_source(
  self : Planner,
  stage : StageState,
  select_cids : Array[Int32],
  emit_order_by : Bool,
  span : @syntax.Span,
) -> Result[StageState, SqlError] {
  if self.stage_needs_unmat_sstring_source_barrier(
      stage, select_cids, emit_order_by, span,
    ) {
    self.pin_unmat_sstring_source(stage, span)
  } else {
    Ok(stage)
  }
}
