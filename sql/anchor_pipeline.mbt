///|
/// Remap `ColumnRef(cid)` inside an `@rq.Expr` according to `remap`.
fn remap_expr(expr : @rq.Expr, remap : Map[Int32, Int32]) -> @rq.Expr {
  let kind : @rq.ExprKind = match expr.kind {
    ColumnRef(cid) =>
      match remap.get(cid) {
        Some(mapped) => ColumnRef(mapped)
        None => ColumnRef(cid)
      }
    Literal(l) => Literal(l)
    Param(p) => Param(p)
    Unary(op, inner) => Unary(op, remap_expr(inner, remap))
    Binary(op, l, r) => Binary(op, remap_expr(l, remap), remap_expr(r, remap))
    BuiltinCall(name, args) => {
      let next : Array[@rq.Expr] = []
      for a in args {
        next.push(remap_expr(a, remap))
      }
      BuiltinCall(name, next)
    }
    Cast(inner, ty) => Cast(remap_expr(inner, remap), ty)
    Case(branches, otherwise) => {
      let next_br : Array[(@rq.Expr, @rq.Expr)] = []
      for br in branches {
        let (c, v) = br
        next_br.push((remap_expr(c, remap), remap_expr(v, remap)))
      }
      let next_o = match otherwise {
        Some(o) => Some(remap_expr(o, remap))
        None => None
      }
      Case(next_br, next_o)
    }
    SString(parts) => SString(remap_interp_parts(parts, remap))
    FString(parts) => FString(remap_interp_parts(parts, remap))
    Array(items) => {
      let next : Array[@rq.Expr] = []
      for it in items {
        next.push(remap_expr(it, remap))
      }
      Array(next)
    }
    Range(s_opt, e_opt) => {
      let ns = match s_opt {
        Some(s) => Some(remap_expr(s, remap))
        None => None
      }
      let ne = match e_opt {
        Some(e) => Some(remap_expr(e, remap))
        None => None
      }
      Range(ns, ne)
    }
  }
  { kind, span: expr.span, }
}

///|
fn remap_interp_parts(
  parts : Array[@rq.InterpolatePart],
  remap : Map[Int32, Int32],
) -> Array[@rq.InterpolatePart] {
  let out : Array[@rq.InterpolatePart] = []
  for p in parts {
    match p {
      Literal(s) => out.push(Literal(s))
      Expr(e, fmt) => out.push(Expr(remap_expr(e, remap), fmt))
    }
  }
  out
}

///|
fn remap_sorts(
  sorts : Array[@rq.ColumnSort],
  remap : Map[Int32, Int32],
) -> Array[@rq.ColumnSort] {
  let out : Array[@rq.ColumnSort] = []
  for cs in sorts {
    let mapped = match remap.get(cs.column) {
      Some(m) => m
      None => cs.column
    }
    out.push({ direction: cs.direction, column: mapped, })
  }
  out
}

///|
fn remap_cid_array(
  cids : Array[Int32],
  remap : Map[Int32, Int32],
) -> Array[Int32] {
  let out : Array[Int32] = []
  for cid in cids {
    match remap.get(cid) {
      Some(m) => out.push(m)
      None => out.push(cid)
    }
  }
  out
}

///|
fn remap_window(win : @rq.Window, remap : Map[Int32, Int32]) -> @rq.Window {
  let next_frame : @rq.WindowFrame? = match win.frame {
    Some(wf) =>
      Some({
        kind: wf.kind,
        start: match wf.start {
          Some(s) => Some(remap_expr(s, remap))
          None => None
        },
        end: match wf.end {
          Some(e) => Some(remap_expr(e, remap))
          None => None
        },
      })
    None => None
  }
  {
    frame: next_frame,
    partition: remap_cid_array(win.partition, remap),
    sort: remap_sorts(win.sort, remap),
  }
}

///|
fn remap_transform(
  tr : @rq.Transform,
  remap : Map[Int32, Int32],
) -> @rq.Transform {
  match tr {
    Compute(comp) =>
      Compute({
        id: comp.id,
        expr: remap_expr(comp.expr, remap),
        window: match comp.window {
          Some(w) => Some(remap_window(w, remap))
          None => None
        },
        is_aggregation: comp.is_aggregation,
        name: comp.name,
        span: comp.span,
      })
    Filter(pred) => Filter(remap_expr(pred, remap))
    Sort(sorts) => Sort(remap_sorts(sorts, remap))
    Take(take) =>
      Take({
        range_start: match take.range_start {
          Some(e) => Some(remap_expr(e, remap))
          None => None
        },
        range_end: match take.range_end {
          Some(e) => Some(remap_expr(e, remap))
          None => None
        },
        partition: remap_cid_array(take.partition, remap),
        sort: remap_sorts(take.sort, remap),
      })
    Select(cids) => {
      let next : Array[Int32] = []
      for cid in cids {
        match remap.get(cid) {
          Some(m) => next.push(m)
          None => next.push(cid)
        }
      }
      Select(next)
    }
    Join(side, right_tref, cond, jspan) =>
      Join(side, right_tref, remap_expr(cond, remap), jspan)
    Aggregate(part_cids, agg_cids) => {
      let next_part : Array[Int32] = []
      for cid in part_cids {
        match remap.get(cid) {
          Some(m) => next_part.push(m)
          None => next_part.push(cid)
        }
      }
      let next_agg : Array[Int32] = []
      for cid in agg_cids {
        match remap.get(cid) {
          Some(m) => next_agg.push(m)
          None => next_agg.push(cid)
        }
      }
      Aggregate(next_part, next_agg)
    }
    SetOp(kind, bottom_tref, mapping, sspan) => {
      let next_map : Array[(Int32, Int32, Int32)] = []
      for triple in mapping {
        let (out_cid, l_cid, r_cid) = triple
        let next_l = match remap.get(l_cid) {
          Some(m) => m
          None => l_cid
        }
        next_map.push((out_cid, next_l, r_cid))
      }
      SetOp(kind, bottom_tref, next_map, sspan)
    }
    other => other
  }
}

///|
/// Core Anchor CTE planner for a `RelationKind::Pipeline(transforms)`.
/// Returns `(body, positional_cte_columns, sqlite_needs_materialized, unmat_sstring)` where
/// `positional_cte_columns` is populated when `is_cte == true` to support positional
/// `TableDecl` column mapping in outer queries.
fn Planner::plan_pipeline(
  self : Planner,
  raw_transforms : Array[@rq.Transform],
  span : @syntax.Span,
  is_cte : Bool,
  force_alias_extra_singles : Bool,
  allow_drop_trailing_sort~ : Bool = false,
) -> Result[
  (SqlBody, Array[CtePosCol?], Bool, UnmatSStringKind, Bool),
  SqlError,
] {
  match self.validate_pipeline(raw_transforms, span) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  // Iteratively inline `From(tref)` pointing to a `Pipeline` `TableDecl` when:
  // 1. `decl` has an unconsumed trailing `Sort` (preserving sort order in both SQLite and ANSI SQL
  //    whether the consumer is closed or open), OR
  // 2. the consumer is open on `tref`'s wildcard and materializing the CTE would cause shadowing or `_expr_N` leakage, OR
  // 3. on SQLite top-level, `decl` is an open-wildcard `SetOp` (so `let u = (from a | append b) | from u` emits zero-CTE top-level UNION ALL).
  let mut transforms = raw_transforms
  let inlined_tref_map : Map[Int32, Int32] = Map([])
  let inlined_remapped_cids : Map[Int32, Bool] = Map([])
  let inlined_setop_trefs : Map[Int32, Array[Int32]] = Map([])
  let inlined_decls : Array[Int32] = []
  let mut inline_steps : Int32 = 0
  while true {
    guard transforms[0] is From(tref) else { break }
    let decl = match self.require_table_decl(tref.source, span) {
      Ok(d) => d
      Err(e) => return Err(e)
    }
    let must_inline_shared = @rq.should_inline_from_table_decl(
      self.query,
      decl,
      tref,
      transforms,
    )
    let must_inline_for_open_setop = !is_cte &&
      self.dialect == Sqlite &&
      self.table_decl_is_open_setop(decl)
    if must_inline_shared || must_inline_for_open_setop {
      guard decl.relation.kind is Pipeline(inner_trs) else { break }
      if inlined_decls.contains(decl.id) ||
        self.active_table_decls.contains(decl.id) {
        return Err(
          SqlError::new(
            InvalidIr,
            "cyclic table declaration detected while inlining table id \{decl.id}",
            span,
          ),
        )
      }
      inline_steps += 1
      if inline_steps > self.limits.max_cte_count + 16 {
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "nested table declaration inlining depth exceeded safety limit",
            span,
          ),
        )
      }
      match self.validate_pipeline(inner_trs, decl.relation.span) {
        Ok(_) => ()
        Err(e) => return Err(e)
      }
      guard inner_trs[inner_trs.length() - 1] is Select(inner_sel_cids) else {
        return Err(
          SqlError::new(
            InvalidIr,
            "table declaration pipeline must end with `Select`",
            decl.relation.span,
          ),
        )
      }
      if inner_sel_cids.length() != decl.relation.columns.length() ||
        tref.columns.length() < decl.relation.columns.length() {
        return Err(
          SqlError::new(
            InvalidIr,
            "table declaration `Select` columns do not match `Relation.columns`",
            decl.relation.span,
          ),
        )
      }
      inlined_decls.push(decl.id)
      let remap : Map[Int32, Int32] = Map([])
      let mut mapped_wc_target : Int32? = None
      let mut multi_wc_targets = false
      for i in 0..<inner_sel_cids.length() {
        let (rel_col, outer_cid) = tref.columns[i]
        let inner_cid = inner_sel_cids[i]
        remap.set(outer_cid, inner_cid)
        inlined_remapped_cids.set(outer_cid, true)
        match rel_col {
          Wildcard =>
            match self.query.column_meta(inner_cid) {
              Some(meta) =>
                match meta.origin {
                  TableWildcard(_, inner_tref_id) =>
                    match mapped_wc_target {
                      None => mapped_wc_target = Some(inner_tref_id)
                      Some(prev) if prev == inner_tref_id => ()
                      Some(_) => multi_wc_targets = true
                    }
                  SetOp(_, _, _) if self.is_wildcard_cid(inner_cid) =>
                    match inlined_setop_trefs.get(inner_cid) {
                      Some(arr) => arr.push(tref.id)
                      None => inlined_setop_trefs.set(inner_cid, [tref.id])
                    }
                  LoopCol(_, _) if self.is_wildcard_cid(inner_cid) => {
                    for tr in inner_trs {
                      match tr {
                        From(inner_tref) | Join(_, inner_tref, _, _) =>
                          for pair in inner_tref.columns {
                            match pair {
                              (Wildcard, wc) if wc == inner_cid =>
                                match mapped_wc_target {
                                  None => mapped_wc_target = Some(inner_tref.id)
                                  Some(prev) if prev == inner_tref.id => ()
                                  Some(_) => multi_wc_targets = true
                                }
                              _ => ()
                            }
                          }
                        _ => ()
                      }
                    }
                    match inlined_setop_trefs.get(inner_cid) {
                      Some(arr) => arr.push(tref.id)
                      None => inlined_setop_trefs.set(inner_cid, [tref.id])
                    }
                  }
                  _ => ()
                }
              None => ()
            }
          Single(_) => ()
        }
      }
      if !multi_wc_targets {
        match mapped_wc_target {
          Some(target_tref_id) if target_tref_id != tref.id =>
            inlined_tref_map.set(tref.id, target_tref_id)
          _ => ()
        }
      }
      let merged : Array[@rq.Transform] = [inner_trs[0]]
      for i in 1..<(inner_trs.length() - 1) {
        merged.push(inner_trs[i])
      }
      for i in 1..<transforms.length() {
        merged.push(remap_transform(transforms[i], remap))
      }
      transforms = merged
      match self.validate_pipeline(transforms, span) {
        Ok(_) => ()
        Err(e) => return Err(e)
      }
    } else {
      break
    }
  }
  guard transforms[0] is From(initial_tref) else {
    return Err(
      SqlError::new(InvalidIr, "pipeline must begin with `From`", span),
    )
  }
  let initial_decl = match self.require_table_decl(initial_tref.source, span) {
    Ok(d) => d
    Err(e) => return Err(e)
  }
  // Fast paths for direct top-level Literal and SString relations without extra transforms.
  if !is_cte {
    match initial_decl.relation.kind {
      Literal(col_names, rows) if self.is_identity_literal_pipeline(
          col_names, initial_tref, transforms,
        ) =>
        match
          self.build_literal_union_all(
            col_names,
            rows,
            false,
            initial_decl.relation.span,
          ) {
          Ok(body) => return Ok((body, [], false, NoUnmatSString, false))
          Err(e) => return Err(e)
        }
      SString(parts) if is_passthrough_sstring_pipeline(
          initial_tref, transforms,
        ) =>
        match self.build_sstring_body(parts, initial_decl.relation.span) {
          Ok(body) =>
            return Ok((body, [], false, FlattenableUnmatSString, false))
          Err(e) => return Err(e)
        }
      _ => ()
    }
  }
  // Initialize Stage 0 from `initial_tref`.
  let consumer_is_closed = !self.downstream_selects_tref_wildcard(
    transforms, 1, initial_tref,
  )
  let stage = match
    self.init_stage_from_tref(
      initial_tref, initial_decl, consumer_is_closed, inlined_tref_map, inlined_remapped_cids,
      inlined_setop_trefs, span,
    ) {
    Ok(s) => s
    Err(e) => return Err(e)
  }
  transforms = match self.prepare_rank_pipeline(transforms, stage) {
    Ok(prepared) => prepared
    Err(e) => return Err(e)
  }
  // Walk intermediate transforms 1 ..< transforms.length() - 1.
  let mut cur = stage
  let pending_agg_computes : Array[@rq.Compute] = []
  let mut pending_agg_start_idx : Int32 = -1
  let mut pending_pre_setop_select : Array[Int32]? = None
  let ensure_no_pending_agg = fn(sp : @syntax.Span) -> Result[Unit, SqlError] {
    if !pending_agg_computes.is_empty() {
      return Err(
        SqlError::new(
          InvalidIr,
          "aggregate `Compute(is_aggregation: true)` must be immediately followed by `Transform::Aggregate`",
          sp,
        ),
      )
    }
    Ok(())
  }
  let last_idx = transforms.length() - 1
  for i in 1..<last_idx {
    let tr = transforms[i]
    match tr {
      Compute(comp) => {
        if self.dialect == Sqlite {
          match
            self.check_sqlite_lost_affinity_expr(cur, comp.expr, comp.span) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
        }
        if comp.is_aggregation {
          if comp.window is Some(_) {
            return Err(
              SqlError::new(
                InvalidIr,
                "compute cid \{comp.id} cannot be both an aggregation and a window computation",
                comp.span,
              ),
            )
          }
          if pending_agg_computes.is_empty() {
            pending_agg_start_idx = i
          }
          pending_agg_computes.push(comp)
          continue
        }
        match ensure_no_pending_agg(comp.span) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
        let open_after = self.stage_has_live_wildcard_before(
          transforms,
          i,
          cur.order_by,
        )
        match comp.window {
          Some(win) => {
            let need_split = cur.has_take ||
              cur.has_aggregate ||
              !cur.distinct_on.is_empty() ||
              !cur.qualifies.is_empty() ||
              self.window_compute_depends_on_window(cur, comp, win) ||
              (
                !open_after &&
                window_compute_uses_sstring_stage_compute(cur, comp, win)
              )
            if need_split {
              cur = match
                self.split_stage_into_cte(
                  cur, transforms, i, open_after, true, span,
                ) {
                Ok(next) => next
                Err(e) => return Err(e)
              }
            }
            // Eagerly validate every window compute in the exact current stage scope
            // before any dead-column pruning so invalid windows (e.g. `lag (-1) salary`,
            // non-int frame, SQLite `stddev`) always emit identical diagnostics whether
            // selected or dropped downstream.
            let val_cids : Array[Int32] = []
            collect_compute_cids(comp, val_cids, Map([]))
            let base_val_ctx = self.build_stage_expr_ctx(
              cur,
              val_cids,
              None,
              false,
              !cur.joins.is_empty(),
              false,
              true,
            )
            let val_ctx : ExprRenderCtx = {
              ..base_val_ctx,
              validate_only: true,
            }
            match render_window_compute(comp, val_ctx) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
            cur.window_computes.set(comp.id, comp)
          }
          None =>
            if !cur.has_aggregate {
              // Row-local arithmetic can share the SELECT with LIMIT.
              // Keep other expressions on the original side of the boundary.
              let take_requires_split = cur.has_take &&
                (
                  !cur.window_computes.is_empty() ||
                  !is_simple_take_projection(comp.expr) ||
                  stage_expr_contains_any_sstring(cur, comp.expr, Map([]))
                )
              if take_requires_split ||
                !cur.distinct_on.is_empty() ||
                self.expr_reuses_window_compute(comp.expr, cur) ||
                (
                  !cur.qualifies.is_empty() &&
                  stage_expr_contains_any_sstring(cur, comp.expr, Map([]))
                ) {
                cur = match
                  self.split_stage_into_cte(
                    cur, transforms, i, open_after, true, span,
                  ) {
                  Ok(next) => next
                  Err(e) => return Err(e)
                }
              } else if !open_after &&
                self.expr_uses_stage_compute(comp.expr, cur) {
                cur = match
                  self.split_stage_into_cte(
                    cur, transforms, i, false, true, span,
                  ) {
                  Ok(next) => next
                  Err(e) => return Err(e)
                }
              }
              cur.stage_computes.set(comp.id, comp)
              // Post-aggregate scalar `Compute` (e.g. `derive` / `select` after `aggregate`).
            } else if cur.has_take {
              cur = match
                self.split_stage_into_cte(
                  cur, transforms, i, open_after, true, span,
                ) {
                Ok(next) => next
                Err(e) => return Err(e)
              }
              cur.stage_computes.set(comp.id, comp)
            } else if !open_after &&
              self.expr_uses_post_agg_compute(comp.expr, cur) {
              cur = match
                self.split_stage_into_cte(cur, transforms, i, false, true, span) {
                Ok(next) => next
                Err(e) => return Err(e)
              }
              cur.stage_computes.set(comp.id, comp)
            } else {
              cur.post_agg_computes.set(comp.id, comp)
            }
        }
      }
      Aggregate(partition_cids, agg_cids) => {
        if partition_cids.is_empty() && agg_cids.is_empty() {
          return Err(
            SqlError::new(
              InvalidIr,
              "`Aggregate` transform cannot have both empty partition and empty aggregate columns",
              span,
            ),
          )
        }
        if agg_cids.length() != pending_agg_computes.length() {
          return Err(
            SqlError::new(
              InvalidIr,
              "`Aggregate` column count (\{agg_cids.length()}) does not match preceding aggregate `Compute` count (\{pending_agg_computes.length()})",
              span,
            ),
          )
        }
        let pending_by_id : Map[Int32, @rq.Compute] = Map([])
        for comp in pending_agg_computes {
          if pending_by_id.contains(comp.id) {
            return Err(
              SqlError::new(
                InvalidIr,
                "duplicate aggregate `Compute` id \{comp.id} before `Aggregate`",
                comp.span,
              ),
            )
          }
          pending_by_id.set(comp.id, comp)
        }
        let seen_agg_cids : Map[Int32, Bool] = Map([])
        for acid in agg_cids {
          if !pending_by_id.contains(acid) || seen_agg_cids.contains(acid) {
            return Err(
              SqlError::new(
                InvalidIr,
                "`Aggregate` cid \{acid} does not correspond 1-to-1 with preceding aggregate `Compute`s",
                span,
              ),
            )
          }
          seen_agg_cids.set(acid, true)
        }
        let mut need_pre_cte = cur.has_take ||
          cur.has_aggregate ||
          !cur.window_computes.is_empty() ||
          !cur.distinct_on.is_empty() ||
          !cur.qualifies.is_empty()
        if !need_pre_cte {
          for pcid in partition_cids {
            if cur.stage_computes.contains(pcid) {
              need_pre_cte = true
              break
            }
          }
        }
        if !need_pre_cte {
          for comp in pending_agg_computes {
            if self.expr_uses_stage_compute(comp.expr, cur) {
              need_pre_cte = true
              break
            }
          }
        }
        if need_pre_cte {
          let split_idx = if pending_agg_start_idx >= 0 {
            pending_agg_start_idx
          } else {
            i
          }
          cur = match
            self.split_stage_into_cte(
              cur, transforms, split_idx, false, false, span,
            ) {
            Ok(next) => next
            Err(e) => return Err(e)
          }
        }
        cur.has_aggregate = true
        cur.group_by = partition_cids.copy()
        cur.order_by = []
        cur.has_local_order = false
        for comp in pending_agg_computes {
          cur.agg_computes.set(comp.id, comp)
        }
        pending_agg_computes.clear()
        pending_agg_start_idx = -1
      }
      Filter(pred) => {
        match ensure_no_pending_agg(pred.span) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
        if self.dialect == Sqlite {
          match self.check_sqlite_lost_affinity_expr(cur, pred, pred.span) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
        }
        let open_after = self.stage_has_live_wildcard_before(
          transforms,
          i,
          cur.order_by,
        )
        if !cur.has_aggregate {
          if cur.has_take || !cur.distinct_on.is_empty() {
            cur = match
              self.split_stage_into_cte(
                cur, transforms, i, open_after, true, span,
              ) {
              Ok(next) => next
              Err(e) => return Err(e)
            }
            cur.wheres.push(pred)
          } else if supports_qualify(self.dialect) &&
            (!cur.window_computes.is_empty() || !cur.qualifies.is_empty()) &&
            !stage_expr_contains_any_sstring(cur, pred, Map([])) {
            cur.qualifies.push(pred)
          } else if !cur.window_computes.is_empty() || !cur.qualifies.is_empty() {
            cur = match
              self.split_stage_into_cte(
                cur, transforms, i, open_after, true, span,
              ) {
              Ok(next) => next
              Err(e) => return Err(e)
            }
            cur.wheres.push(pred)
          } else if !open_after && self.expr_uses_stage_compute(pred, cur) {
            cur = match
              self.split_stage_into_cte(cur, transforms, i, false, true, span) {
              Ok(next) => next
              Err(e) => return Err(e)
            }
            cur.wheres.push(pred)
          } else {
            cur.wheres.push(pred)
          }
        } else if cur.has_take ||
          cur.group_by.is_empty() ||
          self.expr_uses_post_agg_compute(pred, cur) {
          // B4: post-`take` filter, ANY filter after a 0-key global aggregate, or
          // a filter referencing post-aggregate `derive` must split a CTE and use outer `WHERE`.
          cur = match
            self.split_stage_into_cte(
              cur, transforms, i, open_after, true, span,
            ) {
            Ok(next) => next
            Err(e) => return Err(e)
          }
          cur.wheres.push(pred)
        } else {
          // Keyed `GROUP BY` aggregate with filter referencing only group keys & `agg_computes` -> `HAVING`.
          cur.havings.push(pred)
        }
      }
      Sort(sorts) => {
        match ensure_no_pending_agg(span) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
        if sorts.is_empty() {
          // Clear-sort instruction (e.g. exiting `group`):
          // If the current stage already has a `Take` or `DISTINCT ON` bound to
          // `cur.order_by`, seal it into a CTE with `carry_sort = false` so the
          // consumed `ORDER BY ... LIMIT` is preserved inside the CTE while the
          // outer stage continues unsorted. Otherwise just clear `cur.order_by`.
          if cur.has_take || !cur.distinct_on.is_empty() {
            let open_after = self.stage_has_live_wildcard_before(
              transforms,
              i,
              [],
            )
            cur = match
              self.split_stage_into_cte(
                cur, transforms, i, open_after, false, span,
              ) {
              Ok(next) => next
              Err(e) => return Err(e)
            }
          }
          cur.order_by = []
          cur.has_local_order = false
        } else {
          let open_after = self.stage_has_live_wildcard_before(
            transforms,
            i,
            cur.order_by,
          )
          let sort_needs_win_split = self.window_sort_needs_pre_split(
            cur,
            sorts,
            transforms,
            i + 1,
            open_after,
            false,
            i,
            span,
          )
          if cur.has_take || !cur.distinct_on.is_empty() || sort_needs_win_split {
            cur = match
              self.split_stage_into_cte(
                cur, transforms, i, open_after, true, span,
              ) {
              Ok(next) => next
              Err(e) => return Err(e)
            }
          }
          cur.order_by = sorts
          cur.has_local_order = true
        }
      }
      Take(take) => {
        match ensure_no_pending_agg(span) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
        if !take.partition.is_empty() {
          let part_range = match
            eval_partition_take_range(take, self.dialect, span) {
            Ok(r) => r
            Err(e) => return Err(e)
          }
          let open_after = self.stage_has_live_wildcard_before(
            transforms,
            i + 1,
            cur.order_by,
          )
          let mut ptake_uses_sstring_sc = false
          for pcid in take.partition {
            if stage_cid_uses_sstring_compute(cur, pcid) {
              ptake_uses_sstring_sc = true
              break
            }
          }
          if !ptake_uses_sstring_sc {
            for cs in take.sort {
              if stage_cid_uses_sstring_compute(cur, cs.column) {
                ptake_uses_sstring_sc = true
                break
              }
            }
          }
          let mut ptake_has_pure_const = false
          if self.dialect == Postgres {
            for pcid in take.partition {
              if stage_cid_is_pure_constant(cur, pcid, span) {
                ptake_has_pure_const = true
                break
              }
            }
            if !ptake_has_pure_const {
              for cs in take.sort {
                if stage_cid_is_pure_constant(cur, cs.column, span) {
                  ptake_has_pure_const = true
                  break
                }
              }
            }
          }
          let can_pg_distinct_on = self.dialect == Postgres &&
            part_range is AtMost(1L) &&
            !ptake_has_pure_const &&
            !(open_after && ptake_uses_sstring_sc)
          let can_qualify_ptake = supports_qualify(self.dialect) &&
            !(part_range is NoOp) &&
            !(open_after && ptake_uses_sstring_sc)
          match part_range {
            NoOp => {
              // Validate partition/sort expressions without allocating a precursor CTE
              // when `take 1..` is a no-op (even right after a window or aggregate).
              let over_cids : Array[Int32] = []
              for pcid in take.partition {
                over_cids.push(pcid)
              }
              for cs in take.sort {
                over_cids.push(cs.column)
              }
              // When the current stage holds an unvalidated aggregate / post-aggregate compute
              // referenced by `take.partition` or `take.sort`, validate those expressions in
              // the original aggregate scope FIRST so dialect errors (e.g. SQLite `stddev`,
              // post-agg `math.floor`) are never swallowed by the `NoOp` fast path.
              if cur.has_aggregate {
                let agg_reach : Array[Int32] = []
                let agg_seen : Map[Int32, Bool] = Map([])
                let wl : Array[Int32] = []
                for ocid in over_cids {
                  if !agg_seen.contains(ocid) {
                    agg_seen.set(ocid, true)
                    agg_reach.push(ocid)
                    wl.push(ocid)
                  }
                }
                while !wl.is_empty() {
                  let cid = wl.pop().unwrap()
                  let next_expr : @rq.Expr? = match
                    cur.post_agg_computes.get(cid) {
                    Some(c) => Some(c.expr)
                    None =>
                      match cur.agg_computes.get(cid) {
                        Some(c) => Some(c.expr)
                        None =>
                          match cur.stage_computes.get(cid) {
                            Some(c) => Some(c.expr)
                            None => None
                          }
                      }
                  }
                  match next_expr {
                    Some(e) => {
                      let refs : Array[Int32] = []
                      let rseen : Map[Int32, Bool] = Map([])
                      collect_expr_cids(e, refs, rseen)
                      for rcid in refs {
                        if !agg_seen.contains(rcid) {
                          agg_seen.set(rcid, true)
                          agg_reach.push(rcid)
                          wl.push(rcid)
                        }
                      }
                    }
                    None => ()
                  }
                }
                let base_agg_ctx = self.build_stage_expr_ctx(
                  cur,
                  agg_reach,
                  None,
                  false,
                  !cur.joins.is_empty(),
                  true,
                  false,
                )
                let agg_val_ctx : ExprRenderCtx = {
                  ..base_agg_ctx,
                  validate_only: true,
                }
                for cid in agg_reach {
                  if cur.post_agg_computes.contains(cid) ||
                    cur.agg_computes.contains(cid) {
                    let cspan = match self.query.column_meta(cid) {
                      Some(m) => m.span
                      None => span
                    }
                    match
                      render_expr(
                        { kind: ColumnRef(cid), span: cspan, },
                        agg_val_ctx,
                      ) {
                      Ok(_) => ()
                      Err(e) => return Err(e)
                    }
                  }
                }
              }
              let base_ctx = self.build_stage_expr_ctx(
                cur,
                over_cids,
                None,
                false,
                !cur.joins.is_empty(),
                false,
                false,
              )
              // Already-validated window/aggregate columns from the current conceptual stage
              // would become plain CTE columns if materialized; bind them as synthetic source
              // columns so `OVER (...)` validation passes without splitting a redundant CTE.
              for wcid, _ in cur.window_computes {
                base_ctx.bindings.set(wcid, Source("_v", ""))
              }
              for acid, _ in cur.agg_computes {
                base_ctx.bindings.set(acid, Source("_v", ""))
              }
              for pacid, _ in cur.post_agg_computes {
                base_ctx.bindings.set(pacid, Source("_v", ""))
              }
              let noop_ctx : ExprRenderCtx = {
                ..base_ctx,
                validate_only: true,
              }
              let ph_order = if take.sort.is_empty() {
                unsorted_ranking_placeholder_order(
                  self.dialect,
                  "std.row_number",
                )
              } else {
                None
              }
              match
                render_over_clause(
                  take.partition,
                  take.sort,
                  None,
                  span,
                  noop_ctx,
                  placeholder_order=ph_order,
                ) {
                Ok(_) => continue
                Err(e) => return Err(e)
              }
            }
            _ => ()
          }
          if can_pg_distinct_on {
            // Check whether any `DISTINCT ON` partition key depends on a window function
            // (PostgreSQL forbids windows in `DISTINCT ON (...)`, whereas windows ARE permitted
            // in `SELECT` and `ORDER BY` after window evaluation!).
            let mut distinct_on_uses_window = false
            let mut distinct_order_win_uses_sstring = false
            if !cur.window_computes.is_empty() {
              for pcid in take.partition {
                if depends_on_window(cur, pcid) {
                  distinct_on_uses_window = true
                  break
                }
              }
              for cs in take.sort {
                if depends_on_window(cur, cs.column) &&
                  stage_expr_contains_any_sstring(
                    cur,
                    { kind: ColumnRef(cs.column), span, },
                    Map([]),
                  ) {
                  distinct_order_win_uses_sstring = true
                  break
                }
              }
            }
            // When `open_after` is true and a window exists in the current stage, splitting a CTE
            // projecting `*` + window column is forbidden by the open-wildcard guard; however, if
            // no `DISTINCT ON` key depends on a window (and no volatile s-string window is sorted),
            // PostgreSQL evaluates `WINDOW` before `DISTINCT ON` and permits window expressions in
            // both `SELECT` and `ORDER BY`, so we can attach `DISTINCT ON` directly without a CTE!
            let can_keep_open_window_stage = open_after &&
              !cur.window_computes.is_empty() &&
              !cur.has_take &&
              !cur.has_aggregate &&
              cur.distinct_on.is_empty() &&
              !ptake_uses_sstring_sc &&
              !distinct_on_uses_window &&
              !distinct_order_win_uses_sstring
            if !can_keep_open_window_stage &&
              (
                cur.has_take ||
                cur.has_aggregate ||
                !cur.window_computes.is_empty() ||
                !cur.distinct_on.is_empty() ||
                ptake_uses_sstring_sc
              ) {
              cur = match
                self.split_stage_into_cte(
                  cur, transforms, i, open_after, true, span,
                ) {
                Ok(next) => next
                Err(e) => return Err(e)
              }
            }
            // Build deduplicated `DISTINCT ON` keys and matching leftmost `ORDER BY`.
            let d_keys : Array[Int32] = []
            let seen_dk : Map[Int32, Bool] = Map([])
            for pcid in take.partition {
              if !seen_dk.contains(pcid) {
                seen_dk.set(pcid, true)
                d_keys.push(pcid)
              }
            }
            let d_order : Array[@rq.ColumnSort] = []
            let seen_ord : Map[Int32, Bool] = Map([])
            for pcid in d_keys {
              let mut dir : @rq.SortDirection = Asc
              for cs in take.sort {
                if cs.column == pcid {
                  dir = cs.direction
                  break
                }
              }
              d_order.push({ column: pcid, direction: dir, })
              seen_ord.set(pcid, true)
            }
            for cs in take.sort {
              if !seen_ord.contains(cs.column) {
                seen_ord.set(cs.column, true)
                d_order.push(cs)
              }
            }
            // Eagerly validate `DISTINCT ON` (windows disallowed) and `ORDER BY`
            // (windows permitted when kept in-stage on PostgreSQL).
            let val_cids : Array[Int32] = []
            for cs in d_order {
              val_cids.push(cs.column)
            }
            let base_key_val_ctx = self.build_stage_expr_ctx(
              cur,
              val_cids,
              None,
              false,
              !cur.joins.is_empty(),
              false,
              false,
            )
            let key_val_ctx : ExprRenderCtx = {
              ..base_key_val_ctx,
              validate_only: true,
            }
            for dcid in d_keys {
              let cspan = match self.query.column_meta(dcid) {
                Some(m) => m.span
                None => span
              }
              match
                render_expr(
                  { kind: ColumnRef(dcid), span: cspan, },
                  key_val_ctx,
                ) {
                Ok(_) => ()
                Err(e) => return Err(e)
              }
            }
            let base_ord_val_ctx = self.build_stage_expr_ctx(
              cur,
              val_cids,
              None,
              false,
              !cur.joins.is_empty(),
              false,
              !cur.window_computes.is_empty(),
            )
            let ord_val_ctx : ExprRenderCtx = {
              ..base_ord_val_ctx,
              validate_only: true,
            }
            for cs in d_order {
              let cspan = match self.query.column_meta(cs.column) {
                Some(m) => m.span
                None => span
              }
              match
                render_expr(
                  { kind: ColumnRef(cs.column), span: cspan, },
                  ord_val_ctx,
                ) {
                Ok(_) => ()
                Err(e) => return Err(e)
              }
            }
            let saved_outer_sort = cur.order_by.copy()
            cur.distinct_on = d_keys
            cur.distinct_on_order = d_order
            if !saved_outer_sort.is_empty() {
              // Materialize `DISTINCT ON` into a CTE so prior outer `sort` stays preserved.
              cur.order_by = saved_outer_sort
              cur = match
                self.split_stage_into_cte(
                  cur,
                  transforms,
                  i + 1,
                  open_after,
                  true,
                  span,
                ) {
                Ok(next) => next
                Err(e) => return Err(e)
              }
            }
            continue
          }
          if can_qualify_ptake {
            if cur.has_take ||
              cur.has_aggregate ||
              !cur.window_computes.is_empty() ||
              !cur.qualifies.is_empty() ||
              !cur.distinct_on.is_empty() ||
              ptake_uses_sstring_sc {
              cur = match
                self.split_stage_into_cte(
                  cur, transforms, i, open_after, true, span,
                ) {
                Ok(next) => next
                Err(e) => return Err(e)
              }
            }
            let rank_cid = self.alloc_synth_cid()
            let rank_comp : @rq.Compute = {
              id: rank_cid,
              expr: { kind: BuiltinCall("std.row_number", []), span, },
              window: Some({
                partition: take.partition.copy(),
                sort: take.sort.copy(),
                frame: None,
              }),
              is_aggregation: false,
              name: None,
              span,
            }
            let val_cids : Array[Int32] = []
            for pcid in take.partition {
              val_cids.push(pcid)
            }
            for cs in take.sort {
              val_cids.push(cs.column)
            }
            let base_val_ctx = self.build_stage_expr_ctx(
              cur,
              val_cids,
              None,
              false,
              !cur.joins.is_empty(),
              false,
              true,
            )
            let val_ctx : ExprRenderCtx = {
              ..base_val_ctx,
              validate_only: true,
            }
            match render_window_compute(rank_comp, val_ctx) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
            cur.window_computes.set(rank_cid, rank_comp)
            cur.qualifies.push(
              build_partition_take_pred(
                rank_cid,
                part_range,
                self.dialect,
                span,
              ),
            )
            continue
          }
          if cur.has_take ||
            cur.has_aggregate ||
            !cur.window_computes.is_empty() ||
            !cur.distinct_on.is_empty() ||
            !cur.qualifies.is_empty() ||
            ptake_uses_sstring_sc {
            cur = match
              self.split_stage_into_cte(
                cur, transforms, i, open_after, true, span,
              ) {
              Ok(next) => next
              Err(e) => return Err(e)
            }
          }
          let over_cids : Array[Int32] = []
          for pcid in take.partition {
            over_cids.push(pcid)
          }
          for cs in take.sort {
            over_cids.push(cs.column)
          }
          let carried_sort = cur.order_by.copy()
          let after_live_cids = self.collect_live_cids(
            transforms,
            i + 1,
            carried_sort,
          )
          // Pin an unmaterialized SQLite `SString` source BEFORE building `over_ctx`
          // when `after_live_cids` + `over_cids` reference any source column multiple times
          // (or via weighted multi-eval builtins), so `ROW_NUMBER() OVER (...)` and projected
          // columns both read from the materialized barrier.
          let ptake_combined_cids : Array[Int32] = []
          for cid in after_live_cids {
            ptake_combined_cids.push(cid)
          }
          for cid in over_cids {
            ptake_combined_cids.push(cid)
          }
          cur = match
            self.maybe_pin_unmat_sstring_source(
              cur,
              ptake_combined_cids,
              cur.has_take,
              span,
            ) {
            Ok(s) => s
            Err(e) => return Err(e)
          }
          if open_after {
            let live_wc_cids : Array[Int32] = []
            for cid in after_live_cids {
              if self.is_wildcard_cid(cid) {
                live_wc_cids.push(cid)
              }
            }
            if live_wc_cids.is_empty() {
              for wc_cid, _ in cur.wildcard_cids {
                live_wc_cids.push(wc_cid)
              }
            }
            if live_wc_cids.length() >= 2 {
              return Err(
                SqlError::new(
                  UnsupportedFeature,
                  "partitioned `take` cannot split a CTE projecting multiple table wildcards (`t1.*, t2.*`)",
                  span,
                  hint="close the schema with an explicit `select { ... }`",
                ),
              )
            }
            if live_wc_cids.is_empty() {
              return Err(
                SqlError::new(
                  InvalidIr,
                  "expected wildcard column in open-schema partitioned `take`",
                  span,
                ),
              )
            }
            let wc_cid = live_wc_cids[0]
            let wc_tref_id = match self.resolve_wildcard_tref_id(cur, wc_cid) {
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
            let cte_proj_cids : Array[Int32] = []
            let projected_computes : Map[Int32, Bool] = Map([])
            let mut saw_wc = false
            for cid in after_live_cids {
              if cid == wc_cid {
                if !saw_wc {
                  saw_wc = true
                  cte_proj_cids.push(wc_cid)
                }
              } else if cur.stage_computes.contains(cid) ||
                cur.window_computes.contains(cid) {
                if !projected_computes.contains(cid) {
                  projected_computes.set(cid, true)
                  cte_proj_cids.push(cid)
                }
              }
            }
            if !saw_wc {
              cte_proj_cids.insert(0, wc_cid)
            }
            match
              self.check_open_multi_table_split_safe(
                cur, after_live_cids, wc_cid, wc_tref_id, projected_computes, span,
              ) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
            let over_ctx = self.build_stage_expr_ctx(
              cur,
              over_cids,
              None,
              false,
              !cur.joins.is_empty(),
              false,
              false,
            )
            let ph_order = if take.sort.is_empty() {
              unsorted_ranking_placeholder_order(self.dialect, "std.row_number")
            } else {
              None
            }
            let over_sql = match
              render_over_clause(
                take.partition,
                take.sort,
                None,
                span,
                over_ctx,
                placeholder_order=ph_order,
              ) {
              Ok(s) => s
              Err(e) => return Err(e)
            }
            match self.budget.charge_bytes(12, span) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
            let rn_sql = "ROW_NUMBER() " + over_sql
            let rank_cid = self.alloc_synth_cid()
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
            let (raw_cte_select, pos_cols, rank_phys_opt) = match
              self.render_stage_select(
                cur,
                cte_proj_cids,
                cur.has_take,
                true,
                true,
                false,
                Some((rn_sql, rank_cid)),
                span,
              ) {
              Ok(triple) => triple
              Err(e) => return Err(e)
            }
            let cte_select = match (self.dialect, part_range) {
              (Sqlite, AtMostParam(param_name)) => {
                let param_sql = match
                  validate_param_name(param_name, self.dialect, span) {
                  Ok(p) => p
                  Err(e) => return Err(e)
                }
                let guard_limit = "LIMIT CASE WHEN (SELECT 1 FROM (SELECT 1 LIMIT " +
                  param_sql +
                  ")) IS NOT NULL THEN -1 ELSE 0 END"
                match
                  self.budget.charge_bytes(utf8_byte_len(guard_limit), span) {
                  Ok(_) => ()
                  Err(e) => return Err(e)
                }
                { ..raw_cte_select, pagination: Trailing(guard_limit), }
              }
              _ => raw_cte_select
            }
            let rank_phys = match rank_phys_opt {
              Some(p) => p
              None =>
                return Err(
                  SqlError::new(
                    InvalidIr,
                    "missing physical CTE column name for partitioned `take` rank",
                    span,
                  ),
                )
            }
            match self.push_cte(cte_name, Select(cte_select), false, span) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
            let next_source_cols : Map[Int32, SourceColInfo] = Map([])
            for cid, info in cur.source_cols {
              let keep = if cur.joins.is_empty() {
                true
              } else {
                match info.owner_tref_id {
                  Some(tid) =>
                    resolve_inlined_tref_id(tid, cur.inlined_tref_map) ==
                    wc_tref_id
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
            next_source_cols.set(rank_cid, {
              phys_name: rank_phys,
              table_qualifier: q_cte,
              skip_when_wildcard_selected: false,
              owner_tref_id: None,
              lost_affinity: false,
              affinity_prov: KnownNone,
              collation_prov: NoCollation,
            })
            let next_active_tref_quals : Map[Int32, String] = Map([])
            if cur.joins.is_empty() {
              for id, _ in cur.active_tref_quals {
                next_active_tref_quals.set(id, q_cte)
              }
            } else {
              next_active_tref_quals.set(wc_tref_id, q_cte)
            }
            let next_inlined_map : Map[Int32, Int32] = Map([])
            for k, v in cur.inlined_tref_map {
              next_inlined_map.set(k, v)
            }
            let next_inlined_remapped : Map[Int32, Bool] = Map([])
            for k, v in cur.inlined_remapped_cids {
              next_inlined_remapped.set(k, v)
            }
            let next_wcs : Map[Int32, Int32] = Map([])
            let next_setop_wcs : Map[Int32, Int32] = Map([])
            if cur.joins.is_empty() {
              for cid, tid in cur.wildcard_cids {
                next_wcs.set(cid, tid)
              }
              for cid, tid in cur.setop_wc_owners {
                next_setop_wcs.set(cid, tid)
              }
            } else {
              next_wcs.set(wc_cid, wc_tref_id)
              match cur.setop_wc_owners.get(wc_cid) {
                Some(tid) => next_setop_wcs.set(wc_cid, tid)
                None => ()
              }
            }
            let next_wc_extra : Map[Int32, Bool] = Map([])
            if cur.joins.is_empty() {
              for tid, v in cur.wildcard_has_extra_cols {
                next_wc_extra.set(tid, v)
              }
            } else if cur.wildcard_has_extra_cols.contains(wc_tref_id) {
              next_wc_extra.set(wc_tref_id, true)
            }
            next_wc_extra.set(wc_tref_id, true)
            let ptake_unmat_ss : UnmatSStringKind = if cur.unmat_sstring_source !=
              NoUnmatSString ||
              stage_projects_sstring(cur, ptake_combined_cids, span) {
              CoroutineUnmatSString
            } else {
              NoUnmatSString
            }
            let next_stage = StageState::new_from_cte(
              cte_name,
              q_cte,
              next_source_cols,
              next_active_tref_quals,
              next_inlined_map,
              next_inlined_remapped,
              next_wcs,
              Map([]),
              carried_sort,
              setop_wc_owners=next_setop_wcs,
              inlined_setop_trefs=cur.inlined_setop_trefs,
              unmat_sstring_source=ptake_unmat_ss,
              wildcard_has_extra_cols=next_wc_extra,
            )
            next_stage.wheres.push(
              build_partition_take_pred(
                rank_cid,
                part_range,
                self.dialect,
                span,
              ),
            )
            cur = next_stage
            continue
          }
          let over_ctx = self.build_stage_expr_ctx(
            cur,
            over_cids,
            None,
            false,
            !cur.joins.is_empty(),
            false,
            false,
          )
          let ph_order = if take.sort.is_empty() {
            unsorted_ranking_placeholder_order(self.dialect, "std.row_number")
          } else {
            None
          }
          let over_sql = match
            render_over_clause(
              take.partition,
              take.sort,
              None,
              span,
              over_ctx,
              placeholder_order=ph_order,
            ) {
            Ok(s) => s
            Err(e) => return Err(e)
          }
          match self.budget.charge_bytes(12, span) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
          let rn_sql = "ROW_NUMBER() " + over_sql
          let rank_cid = self.alloc_synth_cid()
          let cte_name = match self.alloc_cte_name(span) {
            Ok(n) => n
            Err(e) => return Err(e)
          }
          let q_cte = match self.quote_ident(cte_name, span) {
            Ok(q) => q
            Err(e) => return Err(e)
          }
          let (raw_cte_select, pos_cols, rank_phys_opt) = match
            self.render_stage_select(
              cur,
              after_live_cids,
              cur.has_take,
              true,
              false,
              false,
              Some((rn_sql, rank_cid)),
              span,
            ) {
            Ok(triple) => triple
            Err(e) => return Err(e)
          }
          let cte_select = match (self.dialect, part_range) {
            (Sqlite, AtMostParam(param_name)) => {
              let param_sql = match
                validate_param_name(param_name, self.dialect, span) {
                Ok(p) => p
                Err(e) => return Err(e)
              }
              let guard_limit = "LIMIT CASE WHEN (SELECT 1 FROM (SELECT 1 LIMIT " +
                param_sql +
                ")) IS NOT NULL THEN -1 ELSE 0 END"
              match self.budget.charge_bytes(utf8_byte_len(guard_limit), span) {
                Ok(_) => ()
                Err(e) => return Err(e)
              }
              { ..raw_cte_select, pagination: Trailing(guard_limit), }
            }
            _ => raw_cte_select
          }
          let rank_phys = match rank_phys_opt {
            Some(p) => p
            None =>
              return Err(
                SqlError::new(
                  InvalidIr,
                  "missing physical CTE column name for partitioned `take` rank",
                  span,
                ),
              )
          }
          match self.push_cte(cte_name, Select(cte_select), false, span) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
          let next_source_cols : Map[Int32, SourceColInfo] = Map([])
          for idx in 0..<after_live_cids.length() {
            let cid = after_live_cids[idx]
            match pos_cols[idx] {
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
          next_source_cols.set(rank_cid, {
            phys_name: rank_phys,
            table_qualifier: q_cte,
            skip_when_wildcard_selected: false,
            owner_tref_id: None,
            lost_affinity: false,
            affinity_prov: KnownNone,
            collation_prov: NoCollation,
          })
          let ptake_unmat_ss : UnmatSStringKind = if cur.unmat_sstring_source !=
            NoUnmatSString ||
            stage_projects_sstring(cur, ptake_combined_cids, span) {
            CoroutineUnmatSString
          } else {
            NoUnmatSString
          }
          let next_stage = StageState::new_from_cte(
            cte_name,
            q_cte,
            next_source_cols,
            Map([]),
            Map([]),
            Map([]),
            Map([]),
            Map([]),
            carried_sort,
            inlined_setop_trefs=cur.inlined_setop_trefs,
            unmat_sstring_source=ptake_unmat_ss,
          )
          next_stage.wheres.push(
            build_partition_take_pred(rank_cid, part_range, self.dialect, span),
          )
          cur = next_stage
          continue
        }
        let clause = match eval_take_clause(take, self.dialect, span) {
          Ok(c) => c
          Err(e) => return Err(e)
        }
        if cur.take is Some(previous) &&
          cur.distinct_on.is_empty() &&
          cur.qualifies.is_empty() &&
          !cur.has_aggregate &&
          cur.window_computes.is_empty() &&
          (take.sort.is_empty() || take.sort == cur.order_by) &&
          combine_take_clauses(previous, clause) is Some(combined) {
          cur.take = Some(combined)
          continue
        }
        let open_after = self.stage_has_live_wildcard_before(
          transforms,
          i,
          cur.order_by,
        )
        if cur.has_take || !cur.distinct_on.is_empty() {
          cur = match
            self.split_stage_into_cte(
              cur, transforms, i, open_after, true, span,
            ) {
            Ok(next) => next
            Err(e) => return Err(e)
          }
        }
        if !take.sort.is_empty() &&
          !cur.order_by.is_empty() &&
          cur.order_by != take.sort {
          return Err(
            SqlError::new(
              UnsupportedFeature,
              "`take` specifies a sort order that conflicts with an earlier `sort` in the same stage",
              span,
              hint="place the desired `sort` directly before `take`",
            ),
          )
        }
        let eff_sorts = if !take.sort.is_empty() {
          take.sort
        } else {
          cur.order_by
        }
        let is_real_take = match clause {
          NoOp => false
          _ => true
        }
        if self.window_sort_needs_pre_split(
            cur,
            eff_sorts,
            transforms,
            i + 1,
            open_after,
            is_real_take,
            i,
            span,
          ) {
          cur = match
            self.split_stage_into_cte(
              cur, transforms, i, open_after, true, span,
            ) {
            Ok(next) => next
            Err(e) => return Err(e)
          }
        }
        if !take.sort.is_empty() && cur.order_by.is_empty() {
          cur.order_by = take.sort
          cur.has_local_order = true
        }
        match clause {
          NoOp => ()
          _ => {
            cur.take = Some(clause)
            cur.has_take = true
          }
        }
      }
      Join(side, right_tref, cond, jspan) => {
        match ensure_no_pending_agg(jspan) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
        cur = match
          self.apply_join_transform(
            cur, side, right_tref, cond, transforms, i, jspan,
          ) {
          Ok(next) => next
          Err(e) => return Err(e)
        }
      }
      Select(mid_cids) => {
        match ensure_no_pending_agg(span) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
        if i + 1 < last_idx {
          match transforms[i + 1] {
            SetOp(_, _, _, _) => {
              // Fuse pre-`SetOp` shape-preserving `Select` directly into `apply_setop_transform`
              // so zero-CTE top-level `append` never spends a CTE budget on a shape marker.
              pending_pre_setop_select = Some(mid_cids)
              continue
            }
            _ => ()
          }
        }
        // Intermediate non-final `Select` splits a CTE boundary.
        cur = match
          self.split_intermediate_select(cur, mid_cids, transforms, i, span) {
          Ok(next) => next
          Err(e) => return Err(e)
        }
      }
      SetOp(kind, bottom_tref, mapping, sspan) => {
        match ensure_no_pending_agg(sspan) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
        let pre_sel = pending_pre_setop_select
        pending_pre_setop_select = None
        match
          self.apply_setop_transform(
            cur, kind, bottom_tref, mapping, pre_sel, transforms, i, last_idx, is_cte,
            sspan,
          ) {
          Ok(Done(body, pos_cols, needs_mat, has_unmat_ss)) =>
            return Ok((body, pos_cols, needs_mat, has_unmat_ss, false))
          Ok(Continue(next)) => cur = next
          Err(e) => return Err(e)
        }
      }
      _ =>
        return Err(
          SqlError::new(
            UnsupportedTransform,
            "unsupported transform in SQL backend",
            span,
          ),
        )
    }
  }
  match ensure_no_pending_agg(span) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  // Final `Select`.
  guard transforms[last_idx] is Select(final_cids) else {
    return Err(
      SqlError::new(InvalidIr, "pipeline must end with `Select`", span),
    )
  }
  // Preserve hidden sort columns when this projection establishes its own
  // limited ordering. An inherited order already has its columns in the input
  // CTE, so the final projection can use them directly.
  if !is_cte &&
    cur.has_take &&
    cur.has_local_order &&
    cur.order_by.iter().any(fn(sort) { !final_cids.contains(sort.column) }) &&
    !final_cids.iter().any(fn(cid) { self.is_wildcard_cid(cid) }) &&
    raw_transforms.last() is Some(Select(original_outputs)) &&
    original_outputs
    .iter()
    .any(fn(cid) { cur.stage_computes.get(cid) is Some({ name: None, .. }) }) {
    cur = match
      self.split_stage_into_cte(cur, transforms, last_idx, false, true, span) {
      Ok(next) => next
      Err(e) => return Err(e)
    }
  }
  if !cur.window_computes.is_empty() {
    let open_at_end = self.stage_has_live_wildcard_before(
      transforms,
      last_idx,
      cur.order_by,
    )
    let win_uses : Map[Int32, Int32] = Map([])
    let win_roots : Map[Int32, Int32] = Map([])
    for cid in final_cids {
      win_roots.set(cid, sat_add_pos(win_roots.get(cid).unwrap_or(0), 1))
    }
    let emit_order_at_end = !is_cte || cur.has_take
    // BigQuery requires an analytic function in `SELECT` or `QUALIFY` (not solely in `ORDER BY`).
    // When `QUALIFY` is active and the only live window usage is in `ORDER BY`, split a CTE
    // projecting the window sort column(s) so `QUALIFY` runs after windowing and outer `ORDER BY` hides them.
    let mut need_qualify_order_split = false
    if !is_cte &&
      !cur.qualifies.is_empty() &&
      emit_order_at_end &&
      cur.distinct_on.is_empty() {
      let mut has_win_in_sel_or_qual = false
      for cid in final_cids {
        if depends_on_window(cur, cid) {
          has_win_in_sel_or_qual = true
          break
        }
      }
      if !has_win_in_sel_or_qual {
        for pred in cur.qualifies {
          if expr_depends_on_window(cur, pred) {
            has_win_in_sel_or_qual = true
            break
          }
        }
      }
      if !has_win_in_sel_or_qual {
        for cs in cur.order_by {
          if depends_on_window(cur, cs.column) {
            need_qualify_order_split = true
            break
          }
        }
      }
    }
    if emit_order_at_end {
      if self.dialect == Sqlite || open_at_end || !cur.joins.is_empty() {
        for cs in cur.order_by {
          win_roots.set(
            cs.column,
            sat_add_pos(win_roots.get(cs.column).unwrap_or(0), 1),
          )
        }
      } else {
        let direct_proj : Map[Int32, Bool] = Map([])
        for fcid in final_cids {
          direct_proj.set(fcid, true)
        }
        for cs in cur.order_by {
          if !direct_proj.contains(cs.column) {
            win_roots.set(
              cs.column,
              sat_add_pos(win_roots.get(cs.column).unwrap_or(0), 1),
            )
          }
        }
      }
    }
    if count_stage_window_uses_batch(cur, self.dialect, win_roots, win_uses) {
      return Err(
        SqlError::new(
          InvalidIr,
          "cyclic compute dependency detected while counting window uses",
          span,
        ),
      )
    }
    let mut shared_win_in_final = false
    for _, cnt in win_uses {
      if cnt >= 2 {
        shared_win_in_final = true
        break
      }
    }
    if shared_win_in_final || need_qualify_order_split {
      cur = match
        self.split_stage_into_cte(
          cur, transforms, last_idx, open_at_end, true, span,
        ) {
        Ok(next) => next
        Err(e) => return Err(e)
      }
    }
  }
  if is_cte &&
    !allow_drop_trailing_sort &&
    !cur.has_take &&
    !cur.order_by.is_empty() {
    return Err(
      SqlError::new(
        UnsupportedFeature,
        "CTE cannot preserve an unconsumed trailing `sort` without `take`",
        span,
        hint="move `sort` to the outer query or pair it with `take`",
      ),
    )
  }
  let emit_order_by = !is_cte || cur.has_take
  // B4.2: 0-key global aggregate whose final SELECT items contain no aggregate call and no SString
  // must wrap in a CTE appending `COUNT(*) AS _expr_k` so empty and non-empty inputs always yield 1 row.
  if self.stage_needs_global_agg_wrapper(cur, final_cids, span) {
    let cte_name = match self.alloc_cte_name(span) {
      Ok(n) => n
      Err(e) => return Err(e)
    }
    let q_cte = match self.quote_ident(cte_name, span) {
      Ok(q) => q
      Err(e) => return Err(e)
    }
    let inner_cids : Array[Int32] = []
    let seen_inner : Map[Int32, Bool] = Map([])
    for cid in final_cids {
      if !seen_inner.contains(cid) {
        seen_inner.set(cid, true)
        inner_cids.push(cid)
      }
    }
    if emit_order_by {
      for cs in cur.order_by {
        if !seen_inner.contains(cs.column) {
          seen_inner.set(cs.column, true)
          inner_cids.push(cs.column)
        }
      }
    }
    let (inner_sel, inner_pos_cols, _) = match
      self.render_stage_select(
        cur,
        inner_cids,
        cur.has_take,
        true,
        false,
        true,
        None,
        span,
      ) {
      Ok(triple) => triple
      Err(e) => return Err(e)
    }
    match self.push_cte(cte_name, Select(inner_sel), false, span) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
    let outer_source_cols : Map[Int32, SourceColInfo] = Map([])
    for i in 0..<inner_cids.length() {
      let cid = inner_cids[i]
      match inner_pos_cols[i] {
        Some(pcol) =>
          outer_source_cols.set(cid, {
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
              "missing physical CTE column name for global aggregate cid \{cid}",
              span,
            ),
          )
      }
    }
    let outer_order : Array[@rq.ColumnSort] = if emit_order_by {
      cur.order_by.copy()
    } else {
      []
    }
    let inner_unmat_ss = classify_stage_cte_unmat_sstring(
      cur, inner_cids, false, span,
    )
    let outer_stage = StageState::new_from_cte(
      cte_name,
      q_cte,
      outer_source_cols,
      Map([]),
      Map([]),
      Map([]),
      Map([]),
      Map([]),
      outer_order,
      unmat_sstring_source=inner_unmat_ss,
    )
    let (outer_sel, outer_pos_cols, _) = match
      self.render_stage_select(
        outer_stage,
        final_cids,
        emit_order_by,
        is_cte,
        force_alias_extra_singles,
        false,
        None,
        span,
      ) {
      Ok(triple) => triple
      Err(e) => return Err(e)
    }
    let outer_unmat_ss = classify_stage_cte_unmat_sstring(
      outer_stage, final_cids, false, span,
    )
    return Ok((Select(outer_sel), outer_pos_cols, false, outer_unmat_ss, false))
  }
  let (sel, pos_cols, _) = match
    self.render_stage_select(
      cur,
      final_cids,
      emit_order_by,
      is_cte,
      force_alias_extra_singles,
      false,
      None,
      span,
    ) {
    Ok(triple) => triple
    Err(e) => return Err(e)
  }
  let needs_mat = if is_cte {
    self.cte_needs_sqlite_materialized(cur, final_cids, span)
  } else {
    false
  }
  let unmat_ss = classify_stage_cte_unmat_sstring(
    cur, final_cids, needs_mat, span,
  )
  let mut out_wc_has_extra = false
  for cid in final_cids {
    if self.is_wildcard_cid(cid) {
      match self.resolve_wildcard_tref_id(cur, cid) {
        Some(tid) if cur.wildcard_has_extra_cols.contains(tid) =>
          out_wc_has_extra = true
        _ => ()
      }
      if sel.items.length() > 1 {
        out_wc_has_extra = true
      }
    }
  }
  Ok((Select(sel), pos_cols, needs_mat, unmat_ss, out_wc_has_extra))
}

///|
/// Check whether any live `cid` crossing boundary `from_idx` from the current stage
/// (excluding right-hand `Join` wildcards introduced at `>= from_idx`) is a `TableWildcard`.
fn Planner::stage_has_live_wildcard_before(
  self : Planner,
  transforms : Array[@rq.Transform],
  from_idx : Int32,
  carried_sort : Array[@rq.ColumnSort],
) -> Bool {
  let live = self.collect_live_cids(transforms, from_idx, carried_sort)
  for cid in live {
    if self.is_wildcard_cid(cid) {
      return true
    }
  }
  false
}

///|
/// Initialize Stage 0 from `From(tref)`, materializing any non-`ExternRef` `TableDecl`
/// as a topological CTE and populating `source_cols`, `active_tref_quals`, and `wildcard_cids`.
fn Planner::init_stage_from_tref(
  self : Planner,
  tref : @rq.TableRef,
  decl : @rq.TableDecl,
  consumer_is_closed : Bool,
  inlined_tref_map : Map[Int32, Int32],
  inlined_remapped_cids : Map[Int32, Bool],
  inlined_setop_trefs : Map[Int32, Array[Int32]],
  span : @syntax.Span,
) -> Result[StageState, SqlError] {
  let source_cols : Map[Int32, SourceColInfo] = Map([])
  let used_stage_aliases : Map[String, Bool] = Map([])
  let active_tref_quals : Map[Int32, String] = Map([])
  let wildcard_cids : Map[Int32, Int32] = Map([])
  match decl.relation.kind {
    ExternRef(parts) => {
      let q_path = match self.quote_table_path(parts, decl.relation.span) {
        Ok(q) => q
        Err(e) => return Err(e)
      }
      let path_key = extern_table_path_key(parts)
      let last_seg = parts[parts.length() - 1]
      let preferred_raw = match tref.name {
        Some(n) if !n.is_empty() => n
        _ => last_seg
      }
      let (raw_alias, q_alias) = match
        alloc_stage_alias(
          used_stage_aliases,
          preferred_raw,
          self.dialect,
          decl.relation.span,
        ) {
        Ok(pair) => pair
        Err(e) => return Err(e)
      }
      let from_sql = if parts.length() == 1 && raw_alias == last_seg {
        q_path
      } else {
        format_table_alias(q_path, q_alias, self.dialect)
      }
      active_tref_quals.set(tref.id, q_alias)
      for pair in tref.columns {
        match pair {
          (Wildcard, wc_cid) => wildcard_cids.set(wc_cid, tref.id)
          (Single(Some(col_name)), cid) =>
            source_cols.set(cid, {
              phys_name: col_name,
              table_qualifier: q_alias,
              skip_when_wildcard_selected: false,
              owner_tref_id: Some(tref.id),
              lost_affinity: false,
              affinity_prov: ExternCol(path_key, ascii_to_lower(col_name)),
              collation_prov: HasCollation,
            })
          (Single(None), _) =>
            return Err(
              SqlError::new(
                InvalidIdentifier,
                "external table column cannot have an empty/anonymous name",
                span,
              ),
            )
        }
      }
      Ok({
        from_sql,
        joins: [],
        has_join_on_sstring: false,
        used_stage_aliases,
        active_tref_quals,
        inlined_tref_map,
        inlined_remapped_cids,
        setop_wc_owners: Map([]),
        inlined_setop_trefs,
        unmat_sstring_source: NoUnmatSString,
        source_cols,
        wildcard_cids,
        wildcard_has_extra_cols: Map([]),
        stage_computes: Map([]),
        window_computes: Map([]),
        wheres: [],
        has_aggregate: false,
        group_by: [],
        agg_computes: Map([]),
        post_agg_computes: Map([]),
        havings: [],
        qualifies: [],
        distinct_on: [],
        distinct_on_order: [],
        order_by: [],
        has_local_order: false,
        take: None,
        has_take: false,
      })
    }
    Literal(_, _) | SString(_) | Pipeline(_) | Loop(_, _, _) => {
      if decl.relation.kind is Loop(_, _, _) {
        for pair in tref.columns {
          let (_, cid) = pair
          match self.validate_setop_origin_acyclic(cid, span) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
        }
      }
      let force_alias_extra = consumer_is_closed &&
        table_decl_has_wildcard_and_singles(decl)
      let mat = match
        self.materialize_table_decl(decl, force_alias_extra, span) {
        Ok(m) => m
        Err(e) => return Err(e)
      }
      let (_, q_cte) = match
        alloc_stage_alias(used_stage_aliases, mat.cte_name, self.dialect, span) {
        Ok(pair) => pair
        Err(e) => return Err(e)
      }
      let mut has_wildcard = false
      for rel_col in decl.relation.columns {
        match rel_col {
          Wildcard => has_wildcard = true
          Single(_) => ()
        }
      }
      if has_wildcard {
        active_tref_quals.set(tref.id, q_cte)
      }
      // Bind positional columns 0 ..< pos_cols.length() using the CTE's recorded physical names
      // (avoiding empty-string `TableColumn(..., "")` for anonymous CTE outputs!).
      let pos_count = mat.pos_cols.length()
      for i in 0..<tref.columns.length() {
        let (rel_col, cid) = tref.columns[i]
        if i < pos_count {
          match (rel_col, mat.pos_cols[i]) {
            (Wildcard, _) => wildcard_cids.set(cid, tref.id)
            (Single(_), Some(pcol)) =>
              source_cols.set(cid, {
                phys_name: pcol.phys_name,
                table_qualifier: q_cte,
                skip_when_wildcard_selected: pcol.projected_with_wildcard_same_name,
                owner_tref_id: Some(tref.id),
                lost_affinity: pcol.lost_affinity,
                affinity_prov: pcol.affinity_prov,
                collation_prov: pcol.collation_prov,
              })
            (Single(Some(cname)), None) =>
              source_cols.set(cid, {
                phys_name: cname,
                table_qualifier: q_cte,
                skip_when_wildcard_selected: false,
                owner_tref_id: Some(tref.id),
                lost_affinity: false,
                affinity_prov: Unknown,
                collation_prov: HasCollation,
              })
            (Single(None), None) =>
              return Err(
                SqlError::new(
                  InvalidIr,
                  "anonymous CTE column at position \{i} has no mapped physical column name",
                  span,
                ),
              )
          }
        } else {
          // Wildcard-materialized columns appended after the positional schema.
          match rel_col {
            Wildcard => wildcard_cids.set(cid, tref.id)
            Single(Some(cname)) =>
              source_cols.set(cid, {
                phys_name: cname,
                table_qualifier: q_cte,
                skip_when_wildcard_selected: false,
                owner_tref_id: Some(tref.id),
                lost_affinity: false,
                affinity_prov: self.decl_wildcard_col_affinity(decl, cname),
                collation_prov: HasCollation,
              })
            Single(None) =>
              return Err(
                SqlError::new(
                  InvalidIdentifier,
                  "wildcard-materialized column cannot have an empty name",
                  span,
                ),
              )
          }
        }
      }
      let wildcard_has_extra_cols : Map[Int32, Bool] = Map([])
      if mat.wildcard_has_extra_cols {
        wildcard_has_extra_cols.set(tref.id, true)
      }
      Ok({
        from_sql: q_cte,
        joins: [],
        has_join_on_sstring: false,
        used_stage_aliases,
        active_tref_quals,
        inlined_tref_map,
        inlined_remapped_cids,
        setop_wc_owners: Map([]),
        inlined_setop_trefs,
        unmat_sstring_source: mat.unmat_sstring,
        source_cols,
        wildcard_cids,
        wildcard_has_extra_cols,
        stage_computes: Map([]),
        window_computes: Map([]),
        wheres: [],
        has_aggregate: false,
        group_by: [],
        agg_computes: Map([]),
        post_agg_computes: Map([]),
        havings: [],
        qualifies: [],
        distinct_on: [],
        distinct_on_order: [],
        order_by: [],
        has_local_order: false,
        take: None,
        has_take: false,
      })
    }
  }
}

///|
/// Classify whether `expr` references columns from the left stage, the newly joined `right_tref`,
/// or a raw `SString` (expanding in-stage computes cycle-safely with DAG memoization).
fn Planner::expr_join_sides(
  self : Planner,
  stage : StageState,
  right_tref_id : Int32,
  expr : @rq.Expr,
  visiting : Array[Int32],
) -> (Bool, Bool, Bool) {
  let visiting_map : Map[Int32, Bool] = Map([])
  for v in visiting {
    visiting_map.set(v, true)
  }
  self.expr_join_sides_memo(stage, right_tref_id, expr, visiting_map, Map([]), [
    false,
  ])
}

///|
fn Planner::expr_join_sides_memo(
  self : Planner,
  stage : StageState,
  right_tref_id : Int32,
  expr : @rq.Expr,
  visiting : Map[Int32, Bool],
  memo : Map[Int32, (Bool, Bool, Bool)],
  hit_cycle : Array[Bool],
) -> (Bool, Bool, Bool) {
  let merge = fn(
    a : (Bool, Bool, Bool),
    b : (Bool, Bool, Bool),
  ) -> (Bool, Bool, Bool) {
    (a.0 || b.0, a.1 || b.1, a.2 || b.2)
  }
  match expr.kind {
    ColumnRef(cid) => {
      match memo.get(cid) {
        Some(v) => return v
        None => ()
      }
      if visiting.contains(cid) {
        hit_cycle[0] = true
        return (false, false, false)
      }
      match stage.stage_computes.get(cid) {
        Some(comp) => {
          let prev_cycle = hit_cycle[0]
          hit_cycle[0] = false
          visiting.set(cid, true)
          let r = self.expr_join_sides_memo(
            stage,
            right_tref_id,
            comp.expr,
            visiting,
            memo,
            hit_cycle,
          )
          visiting.remove(cid)
          if !hit_cycle[0] {
            memo.set(cid, r)
          }
          hit_cycle[0] = prev_cycle || hit_cycle[0]
          return r
        }
        None => ()
      }
      let is_right = match stage.source_cols.get(cid) {
        Some(info) =>
          match info.owner_tref_id {
            Some(tid) =>
              resolve_inlined_tref_id(tid, stage.inlined_tref_map) ==
              right_tref_id
            None => false
          }
        None =>
          match self.query.column_meta(cid) {
            Some(meta) =>
              match meta.origin {
                TableColumn(_, tid, _) =>
                  resolve_inlined_tref_id(tid, stage.inlined_tref_map) ==
                  right_tref_id
                _ => false
              }
            None => false
          }
      }
      if is_right {
        (false, true, false)
      } else {
        (true, false, false)
      }
    }
    Literal(_) | Param(_) => (false, false, false)
    Unary(_, inner) | Cast(inner, _) =>
      self.expr_join_sides_memo(
        stage, right_tref_id, inner, visiting, memo, hit_cycle,
      )
    Binary(_, l, r) =>
      merge(
        self.expr_join_sides_memo(
          stage, right_tref_id, l, visiting, memo, hit_cycle,
        ),
        self.expr_join_sides_memo(
          stage, right_tref_id, r, visiting, memo, hit_cycle,
        ),
      )
    BuiltinCall(_, args) | Array(args) => {
      let mut acc = (false, false, false)
      for a in args {
        acc = merge(
          acc,
          self.expr_join_sides_memo(
            stage, right_tref_id, a, visiting, memo, hit_cycle,
          ),
        )
      }
      acc
    }
    Case(branches, otherwise) => {
      let mut acc = (false, false, false)
      for br in branches {
        let (c, v) = br
        acc = merge(
          acc,
          self.expr_join_sides_memo(
            stage, right_tref_id, c, visiting, memo, hit_cycle,
          ),
        )
        acc = merge(
          acc,
          self.expr_join_sides_memo(
            stage, right_tref_id, v, visiting, memo, hit_cycle,
          ),
        )
      }
      match otherwise {
        Some(o) =>
          merge(
            acc,
            self.expr_join_sides_memo(
              stage, right_tref_id, o, visiting, memo, hit_cycle,
            ),
          )
        None => acc
      }
    }
    SString(parts) => {
      let mut acc = (false, false, true)
      for p in parts {
        match p {
          Literal(_) => ()
          Expr(e, _) =>
            acc = merge(
              acc,
              self.expr_join_sides_memo(
                stage, right_tref_id, e, visiting, memo, hit_cycle,
              ),
            )
        }
      }
      acc
    }
    FString(parts) => {
      let mut acc = (false, false, false)
      for p in parts {
        match p {
          Literal(_) => ()
          Expr(e, _) =>
            acc = merge(
              acc,
              self.expr_join_sides_memo(
                stage, right_tref_id, e, visiting, memo, hit_cycle,
              ),
            )
        }
      }
      acc
    }
    Range(s_opt, e_opt) => {
      let mut acc = (false, false, false)
      match s_opt {
        Some(s) =>
          acc = merge(
            acc,
            self.expr_join_sides_memo(
              stage, right_tref_id, s, visiting, memo, hit_cycle,
            ),
          )
        None => ()
      }
      match e_opt {
        Some(e) =>
          acc = merge(
            acc,
            self.expr_join_sides_memo(
              stage, right_tref_id, e, visiting, memo, hit_cycle,
            ),
          )
        None => ()
      }
      acc
    }
  }
}

///|
/// Return `Some(span)` of the first conjunct in `cond` that references both left and right
/// tables via a non-equality expression (e.g. `a.ts < b.ts`, `a.id == b.id || a.k == b.k`).
fn Planner::find_cross_table_non_equi_span(
  self : Planner,
  stage : StageState,
  right_tref_id : Int32,
  cond : @rq.Expr,
) -> @syntax.Span? {
  match cond.kind {
    Binary(And, a, b) =>
      match self.find_cross_table_non_equi_span(stage, right_tref_id, a) {
        Some(sp) => Some(sp)
        None => self.find_cross_table_non_equi_span(stage, right_tref_id, b)
      }
    _ => {
      let (uses_l, uses_r, _) = self.expr_join_sides(
        stage,
        right_tref_id,
        cond,
        [],
      )
      if uses_l && uses_r {
        match cond.kind {
          Binary(Eq, lhs, rhs) => {
            let (ll, lr, _) = self.expr_join_sides(stage, right_tref_id, lhs, [])
            let (rl, rr, _) = self.expr_join_sides(stage, right_tref_id, rhs, [])
            if (ll && !lr && !rl && rr) || (!ll && lr && rl && !rr) {
              return None
            }
          }
          _ => ()
        }
        Some(cond.span)
      } else {
        None
      }
    }
  }
}

///|
/// ClickHouse 25.8 rejects cross-table non-equality conditions in `JOIN ... ON` whenever
/// query-level `SETTINGS join_use_nulls = 1` is active (triggered by any outer join in the query).
/// Fail closed on cross-table non-equality outer joins immediately, and track non-equi `INNER JOIN`s
/// so `plan_query` rejects any query combining an outer join with a non-equi `INNER JOIN`.
fn Planner::check_clickhouse_outer_join_cond(
  self : Planner,
  stage : StageState,
  side : @rq.JoinSide,
  right_tref_id : Int32,
  cond : @rq.Expr,
) -> Result[Unit, SqlError] {
  if self.dialect != Clickhouse {
    return Ok(())
  }
  let bad_opt = self.find_cross_table_non_equi_span(stage, right_tref_id, cond)
  if side == Inner {
    match bad_opt {
      Some(sp) =>
        if self.ch_non_equi_join_span is None {
          self.ch_non_equi_join_span = Some(sp)
        }
      None => ()
    }
    return Ok(())
  }
  self.has_ch_outer_join = true
  match bad_opt {
    Some(sp) =>
      Err(
        SqlError::new(
          UnsupportedFeature,
          "ClickHouse outer join (`\{side.as_str()}`) with cross-table non-equality condition in `ON` is not supported with `SETTINGS join_use_nulls = 1`",
          sp,
          hint="join on equality keys first and apply cross-table inequalities in a subsequent `filter`, or use `join side:inner`",
        ),
      )
    None => Ok(())
  }
}

///|
/// Apply `Transform::Join(side, right_tref, cond, jspan)` enforcing all B3a–B3d boundaries:
/// - B3a: split left CTE on `has_take`, `has_aggregate`, `Right`/`Full` with `wheres`, or
///   `stage_computes` (rejecting open-wildcard `stage_computes` + `Right`/`Full`);
/// - B3b: multi-wildcard CTE splits rejected inside CTE boundaries;
/// - B3c: right-side `TableDecl` trailing-sort rejection + `Wildcard + Single` aliasing/rejection;
/// - B3d: case-insensitive stage alias dedup on raw names + multi-segment `AS alias`.
fn Planner::apply_join_transform(
  self : Planner,
  stage : StageState,
  side : @rq.JoinSide,
  right_tref : @rq.TableRef,
  cond : @rq.Expr,
  transforms : Array[@rq.Transform],
  join_idx : Int32,
  jspan : @syntax.Span,
) -> Result[StageState, SqlError] {
  if side == Full && self.dialect == Mysql {
    return Err(
      SqlError::new(
        UnsupportedFeature,
        "`FULL OUTER JOIN` (`join side:full`) is not supported in `sql.mysql`",
        jspan,
        hint="emulate a full outer join using `join side:left` combined with `append`",
      ),
    )
  }
  let mut cur = stage
  let left_open = self.stage_has_live_wildcard_before(
    transforms,
    join_idx,
    cur.order_by,
  )
  let is_right_or_full = side == Right || side == Full
  // B3a: left-side pre-split check
  if left_open && is_right_or_full && !cur.stage_computes.is_empty() {
    let mut has_deferred_scalar = cur.window_computes.is_empty()
    if !has_deferred_scalar {
      let join_live = self.collect_live_cids(transforms, join_idx, cur.order_by)
      for cid in join_live {
        if cur.stage_computes.contains(cid) && !depends_on_window(cur, cid) {
          has_deferred_scalar = true
          break
        }
      }
    }
    if has_deferred_scalar {
      return Err(
        SqlError::new(
          UnsupportedFeature,
          "cannot apply `\{side.as_str()}` join after `derive` while left-hand wildcard `*` remains open",
          jspan,
          hint="close the left schema with an explicit `select { ... }` before `join side:\{side.as_str()}`",
        ),
      )
    }
  }
  let need_left_split = cur.has_take ||
    cur.has_aggregate ||
    !cur.window_computes.is_empty() ||
    !cur.distinct_on.is_empty() ||
    !cur.qualifies.is_empty() ||
    (is_right_or_full && !cur.wheres.is_empty()) ||
    (!left_open && !cur.stage_computes.is_empty())
  if need_left_split {
    cur = match
      self.split_stage_into_cte(
        cur, transforms, join_idx, left_open, true, jspan,
      ) {
      Ok(next) => next
      Err(e) => return Err(e)
    }
  }
  if self.dialect == Sqlite &&
    cur.unmat_sstring_source != NoUnmatSString &&
    cur.joins.is_empty() {
    cur = match self.pin_unmat_sstring_source(cur, jspan) {
      Ok(next) => next
      Err(e) => return Err(e)
    }
  }
  // Right-side `TableDecl` resolution & materialization (B3b, B3c, B3d)
  let right_decl = match self.require_table_decl(right_tref.source, jspan) {
    Ok(d) => d
    Err(e) => return Err(e)
  }
  let (right_table_sql, right_qual) : (String, String) = match
    right_decl.relation.kind {
    ExternRef(parts) => {
      let q_path = match
        self.quote_table_path(parts, right_decl.relation.span) {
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
          cur.used_stage_aliases,
          preferred_raw,
          self.dialect,
          right_decl.relation.span,
        ) {
        Ok(pair) => pair
        Err(e) => return Err(e)
      }
      let table_sql = if parts.length() == 1 && raw_alias == last_seg {
        q_path
      } else {
        format_table_alias(q_path, q_alias, self.dialect)
      }
      cur.active_tref_quals.set(right_tref.id, q_alias)
      for pair in right_tref.columns {
        match pair {
          (Wildcard, wc_cid) => cur.wildcard_cids.set(wc_cid, right_tref.id)
          (Single(Some(col_name)), cid) =>
            cur.source_cols.set(cid, {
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
      (table_sql, q_alias)
    }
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
            "right-hand table of `join` has an unconsumed trailing `sort` without `take`",
            jspan,
            hint="pair `sort` with `take` inside the joined table or apply `sort` after `join`",
          ),
        )
      }
      let right_wc_selected = self.downstream_selects_tref_wildcard(
        transforms,
        join_idx + 1,
        right_tref,
      )
      let right_has_wc_and_singles = table_decl_has_wildcard_and_singles(
        right_decl,
      )
      if right_has_wc_and_singles && self.table_decl_has_window(right_decl) {
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "right-hand table of `join` exposes wildcard plus window columns on an unknown-schema table",
            jspan,
            hint="close the joined table with an explicit `select { ... }`",
          ),
        )
      }
      if right_wc_selected &&
        right_has_wc_and_singles &&
        self.open_consumer_must_inline_table_decl(
          right_decl, right_tref, transforms,
        ) {
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "right-hand table of `join` exposes wildcard plus anonymous, shadowing, or externally referenced derived columns while selected openly with `*`",
            jspan,
            hint="close the schema with an explicit `select { ... }` on the joined table or outer query",
          ),
        )
      }
      let force_alias_extra = !right_wc_selected && right_has_wc_and_singles
      let mat = match
        self.materialize_table_decl(right_decl, force_alias_extra, jspan) {
        Ok(m) => m
        Err(e) => return Err(e)
      }
      let mut join_cte_name = mat.cte_name
      if self.dialect == Sqlite && mat.unmat_sstring != NoUnmatSString {
        // Pin a branch-local `AS MATERIALIZED` barrier for the joined `SString` CTE
        // (including live-window coroutine CTEs whose coroutine SQLite would restart
        // per outer row in nested-loop joins) without mutating the shared `TableDecl` cache.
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
      } else if mat.unmat_sstring != NoUnmatSString {
        cur.unmat_sstring_source = merge_unmat_sstring(
          cur.unmat_sstring_source,
          mat.unmat_sstring,
        )
      }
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
          cur.used_stage_aliases,
          preferred_raw,
          self.dialect,
          jspan,
        ) {
        Ok(pair) => pair
        Err(e) => return Err(e)
      }
      let table_sql = if raw_alias == join_cte_name {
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
        cur.active_tref_quals.set(right_tref.id, q_alias)
        if mat.wildcard_has_extra_cols {
          cur.wildcard_has_extra_cols.set(right_tref.id, true)
        }
      }
      let pos_count = mat.pos_cols.length()
      for i in 0..<right_tref.columns.length() {
        let (rel_col, cid) = right_tref.columns[i]
        if i < pos_count {
          match (rel_col, mat.pos_cols[i]) {
            (Wildcard, _) => cur.wildcard_cids.set(cid, right_tref.id)
            (Single(_), Some(pcol)) =>
              cur.source_cols.set(cid, {
                phys_name: pcol.phys_name,
                table_qualifier: q_alias,
                skip_when_wildcard_selected: pcol.projected_with_wildcard_same_name,
                owner_tref_id: Some(right_tref.id),
                lost_affinity: pcol.lost_affinity,
                affinity_prov: pcol.affinity_prov,
                collation_prov: pcol.collation_prov,
              })
            (Single(Some(cname)), None) =>
              cur.source_cols.set(cid, {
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
                  "anonymous joined CTE column at position \{i} has no mapped physical column name",
                  jspan,
                ),
              )
          }
        } else {
          match rel_col {
            Wildcard => cur.wildcard_cids.set(cid, right_tref.id)
            Single(Some(cname)) =>
              cur.source_cols.set(cid, {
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
      (table_sql, q_alias)
    }
  }
  let _ = right_qual
  if self.dialect == Sqlite {
    match self.check_sqlite_lost_affinity_expr(cur, cond, jspan) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
  }
  match self.check_clickhouse_outer_join_cond(cur, side, right_tref.id, cond) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  // Render `ON` condition with full table qualification and aggregates disallowed (B6).
  let cond_cids : Array[Int32] = []
  let cond_seen : Map[Int32, Bool] = Map([])
  collect_expr_cids(cond, cond_cids, cond_seen)
  let on_ctx = self.build_stage_expr_ctx(
    cur,
    cond_cids,
    None,
    false,
    true,
    false,
    false,
    context=Predicate,
  )
  let on_r = match render_expr(cond, on_ctx) {
    Ok(r) => r
    Err(e) => return Err(e)
  }
  cur.joins.push({
    side,
    is_cross: false,
    table_sql: right_table_sql,
    on_sql: on_r.sql,
  })
  if stage_expr_contains_any_sstring(cur, cond, Map([])) {
    cur.has_join_on_sstring = true
  }
  Ok(cur)
}
