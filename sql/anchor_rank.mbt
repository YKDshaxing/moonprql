///|
fn rank_validation_arg(comp : @rq.Compute) -> (String, @rq.Expr)? {
  match (comp.window, comp.expr.kind) {
    (
      Some(_),
      BuiltinCall(
        "std.rank"
        | "std.rank_dense"
        | "std.row_number" as name,
        [arg],
      ),
    ) => Some((name, arg))
    _ => None
  }
}

///|
fn collect_compute_cids(
  comp : @rq.Compute,
  refs : Array[Int32],
  seen : Map[Int32, Bool],
) -> Unit {
  if rank_validation_arg(comp) is None {
    collect_expr_cids(comp.expr, refs, seen)
  }
  if comp.window is Some(win) {
    for cid in win.partition {
      if !seen.contains(cid) {
        seen.set(cid, true)
        refs.push(cid)
      }
    }
    for sort in win.sort {
      if !seen.contains(sort.column) {
        seen.set(sort.column, true)
        refs.push(sort.column)
      }
    }
    if win.frame is Some(frame) {
      if frame.start is Some(start) {
        collect_expr_cids(start, refs, seen)
      }
      if frame.end is Some(end) {
        collect_expr_cids(end, refs, seen)
      }
    }
  }
}

///|
fn collect_compute_dependencies(
  refs : Array[Int32],
  computes : Map[Int32, @rq.Compute],
) -> Map[Int32, Bool] {
  let found : Map[Int32, Bool] = Map([])
  let mut i = 0
  while i < refs.length() {
    let cid = refs[i]
    i += 1
    if !found.contains(cid) && computes.get(cid) is Some(comp) {
      found.set(cid, true)
      collect_compute_cids(comp, refs, Map([]))
    }
  }
  found
}

///|
/// Bind logical columns before CTE projection. A previously defined column is
/// a value in this scope, even if its computation is never evaluated by SQL.
fn Planner::rank_validation_ctx(
  self : Planner,
  stage : StageState,
  visible : Map[Int32, Bool],
  refs : Array[Int32],
) -> ExprRenderCtx {
  let bindings : Map[Int32, ColBinding] = Map([])
  for cid in refs {
    if visible.get(cid) is Some(true) {
      continue
    }
    let mut in_scope = visible.get(cid) is Some(false)
    if !in_scope {
      for wc, is_wildcard in visible {
        if is_wildcard && self.cid_matches_setop_wildcard(stage, cid, wc) {
          in_scope = true
          break
        }
      }
    }
    if in_scope && self.query.column_meta(cid) is Some(meta) {
      bindings.set(cid, Source(meta.name.unwrap_or("_v"), ""))
    }
  }
  {
    query: self.query,
    dialect: self.dialect,
    policy: self.policy,
    bindings,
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
    validate_only: true,
    budget: self.budget,
  }
}

///|
/// Validate rank operands in the logical pipeline, then release their column
/// references before planning runtime CTEs.
/// - For live `std.rank` / `std.rank_dense` outputs (reachable from `Select`,
///   `Filter`, `Sort`, `Take`, `Aggregate`, `Join`, or `SetOp`), retain any window
///   `Compute`s reachable from their operand in `self.rank_exec_deps` so those
///   windows execute in a preceding CTE stage (matching `prqlc 0.13.14` and
///   preserving inner runtime errors such as `ABS(INT64_MIN)` overflow).
/// - For dropped `rank`/`rank_dense` outputs, plain scalar operands, and all
///   `std.row_number` operands, prune dead operand computes while still running
///   full static validation (`validate_only`) so invalid expressions are never hidden.
fn Planner::prepare_rank_pipeline(
  self : Planner,
  transforms : Array[@rq.Transform],
  stage : StageState,
) -> Result[Array[@rq.Transform], SqlError] {
  let rank_refs : Array[Int32] = []
  let ref_seen : Map[Int32, Bool] = Map([])
  let mut has_rank_arg = false
  for transform in transforms {
    if transform is Compute(comp) && rank_validation_arg(comp) is Some((_, arg)) {
      has_rank_arg = true
      collect_expr_cids(arg, rank_refs, ref_seen)
    }
  }
  if !has_rank_arg {
    return Ok(transforms)
  }
  let computes : Map[Int32, @rq.Compute] = Map([])
  for transform in transforms {
    if transform is Compute(comp) {
      computes.set(comp.id, comp)
    }
  }
  // Shared pure RQ analysis computes live `std.rank` / `std.rank_dense` nested-window
  // execution dependencies so SQL CTE planning and detailed lineage agree 100%.
  let shared_rank_deps = @rq.compute_live_rank_window_deps(transforms)
  for rank_cid, win_deps in shared_rank_deps {
    self.rank_exec_deps.set(rank_cid, win_deps)
  }
  let candidates = collect_compute_dependencies(rank_refs, computes)
  // Backward runtime reachability from all non-Compute consumers (`Select`, `Filter`,
  // `Sort`, `Take`, `Aggregate`, `Join`, `SetOp`) over ALL computes + `shared_rank_deps`.
  let non_compute_roots : Array[@rq.Transform] = []
  for transform in transforms {
    match transform {
      Compute(_) => ()
      _ => non_compute_roots.push(transform)
    }
  }
  let root_refs = self.collect_live_cids(non_compute_roots, 0, [])
  let live_all : Map[Int32, Bool] = Map([])
  let queue : Array[Int32] = root_refs.copy()
  let mut qi = 0
  while qi < queue.length() {
    let cid = queue[qi]
    qi += 1
    if !live_all.contains(cid) && computes.get(cid) is Some(comp) {
      live_all.set(cid, true)
      collect_compute_cids(comp, queue, Map([]))
      match shared_rank_deps.get(cid) {
        Some(win_deps) =>
          for wcid in win_deps {
            queue.push(wcid)
          }
        None => ()
      }
    }
  }
  let live = live_all
  let mut visible : Map[Int32, Bool] = Map([])
  let runtime : Array[@rq.Transform] = []
  for transform in transforms {
    match transform {
      From(tref) | Join(_, tref, _, _) =>
        for (kind, cid) in tref.columns {
          visible.set(cid, kind == Wildcard)
        }
      Select(cids) => {
        visible = Map([])
        for cid in cids {
          visible.set(cid, self.is_wildcard_cid(cid))
        }
      }
      Aggregate(keys, cids) => {
        visible = Map([])
        for cid in keys {
          visible.set(cid, false)
        }
        for cid in cids {
          visible.set(cid, false)
        }
      }
      SetOp(_, _, mapping, _) => {
        visible = Map([])
        for (cid, _, _) in mapping {
          visible.set(cid, self.is_wildcard_cid(cid))
        }
      }
      Compute(comp) => {
        let mut planned = comp
        if rank_validation_arg(comp) is Some((name, arg)) {
          let refs = []
          collect_expr_cids(arg, refs, Map([]))
          let ctx = self.rank_validation_ctx(stage, visible, refs)
          match validate_discarded_expr(arg, ctx) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
          planned = {
            ..comp,
            expr: { ..comp.expr, kind: BuiltinCall(name, []), },
          }
        }
        let is_candidate = candidates.contains(comp.id)
        // Keep aggregate computes for `Transform::Aggregate`'s list of IDs.
        // Its later projection can still omit an aggregate value that is unused.
        let keep = !is_candidate ||
          comp.is_aggregation ||
          live.contains(comp.id)
        if !keep || (is_candidate && comp.is_aggregation) {
          let refs = []
          collect_compute_cids(planned, refs, Map([]))
          let ctx = self.rank_validation_ctx(stage, visible, refs)
          let checked = if planned.window is Some(_) {
            render_window_compute(planned, { ..ctx, allow_windows: true, })
          } else {
            render_expr(planned.expr, {
              ..ctx,
              allow_aggregates: comp.is_aggregation,
            })
          }
          match checked {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
        }
        visible.set(comp.id, false)
        if keep {
          runtime.push(Compute(planned))
        }
        continue
      }
      _ => ()
    }
    runtime.push(transform)
  }
  Ok(runtime)
}
