///|
priv struct PairMatchFrame {
  pair_key : Int64
  r1 : Int32
  r2 : Int32
  mut phase : Int32
  mut had_cycle : Bool
}

///|
/// Iterative (O(1) host call stack), cycle-safe, pair-memoized check whether `cid`
/// (a `TableColumn` or `SetOp`/`LoopCol`-origin materialized column) belongs to the
/// wildcard lineage rooted at `wc_cid` (`TableWildcard` or `SetOp`/`LoopCol` wildcard).
fn Planner::cid_matches_setop_wildcard(
  self : Planner,
  stage : StageState,
  cid : Int32,
  wc_cid : Int32,
) -> Bool {
  let visiting : Map[Int64, Bool] = Map([])
  let memo : Map[Int64, Bool] = Map([])
  let stack : Array[PairMatchFrame] = []
  let mut cur_cid = cid
  let mut cur_wc = wc_cid
  let mut has_res = false
  let mut last_val = false
  let mut last_cycle = false
  while true {
    if !has_res {
      let pair_key = cid_pair_key(cur_cid, cur_wc)
      match memo.get(pair_key) {
        Some(v) => {
          last_val = v
          last_cycle = false
          has_res = true
        }
        None =>
          if visiting.contains(pair_key) {
            last_val = false
            last_cycle = true
            has_res = true
          } else {
            let mut recurse_pair : (Int32, Int32, Int32, Int32)? = None
            let base_res = match
              (self.query.column_meta(cur_cid), self.query.column_meta(cur_wc)) {
              (Some(cmeta), Some(wmeta)) =>
                match (cmeta.origin, wmeta.origin) {
                  (TableColumn(_, tid1, _), TableWildcard(_, tid2)) =>
                    tid1 == tid2 ||
                    resolve_inlined_tref_id(tid1, stage.inlined_tref_map) ==
                    resolve_inlined_tref_id(tid2, stage.inlined_tref_map)
                  (TableColumn(_, tid1, _), SetOp(_, _, _) | LoopCol(_, _)) => {
                    let resolved_tid1 = resolve_inlined_tref_id(
                      tid1,
                      stage.inlined_tref_map,
                    )
                    match stage.inlined_setop_trefs.get(cur_wc) {
                      Some(outer_tids) => {
                        let mut matched = false
                        for otid in outer_tids {
                          if tid1 == otid ||
                            resolved_tid1 ==
                            resolve_inlined_tref_id(
                              otid,
                              stage.inlined_tref_map,
                            ) {
                            matched = true
                            break
                          }
                        }
                        matched
                      }
                      None => false
                    }
                  }
                  (SetOp(k1, l1, r1), SetOp(k2, l2, r2)) =>
                    if k1 != k2 {
                      false
                    } else {
                      recurse_pair = Some((l1, l2, r1, r2))
                      false
                    }
                  (LoopCol(i1, s1), LoopCol(i2, s2)) => {
                    recurse_pair = Some((i1, i2, s1, s2))
                    false
                  }
                  _ => false
                }
              _ => false
            }
            match recurse_pair {
              Some((l1, l2, r1, r2)) => {
                visiting.set(pair_key, true)
                stack.push({ pair_key, r1, r2, phase: 0, had_cycle: false, })
                cur_cid = l1
                cur_wc = l2
              }
              None => {
                memo.set(pair_key, base_res)
                last_val = base_res
                last_cycle = false
                has_res = true
              }
            }
          }
      }
    } else {
      match stack.pop() {
        None => return last_val
        Some(frame) => {
          let frame_cycle = frame.had_cycle || last_cycle
          if frame.phase == 0 && last_val {
            // Left matched: evaluate right child next
            frame.phase = 1
            frame.had_cycle = frame_cycle
            stack.push(frame)
            cur_cid = frame.r1
            cur_wc = frame.r2
            has_res = false
          } else {
            // Either left short-circuited `false` or right child completed
            let final_val = if frame.phase == 0 { false } else { last_val }
            visiting.remove(frame.pair_key)
            if !frame_cycle {
              memo.set(frame.pair_key, final_val)
            }
            last_val = final_val
            last_cycle = frame_cycle
            has_res = true
          }
        }
      }
    }
  }
  false
}

///|
fn cid_pair_key(a : Int32, b : Int32) -> Int64 {
  (a.to_int64() << 32) | (b.to_int64() & 0xFFFFFFFFL)
}

///|
/// Resolve affinity provenance for a wildcard-materialized column `col_name` on `decl`.
fn Planner::decl_wildcard_col_affinity(
  self : Planner,
  decl : @rq.TableDecl,
  col_name : String,
) -> SqliteAffinityProv {
  let _ = self
  match decl.relation.kind {
    ExternRef(parts) =>
      ExternCol(extern_table_path_key(parts), ascii_to_lower(col_name))
    Literal(_, _) => KnownNone
    _ => Unknown
  }
}

///|
/// Resolve a `cid` into a `SourceColInfo` if it comes from `stage`'s `FROM`/`JOIN` sources
/// (including wildcard-origin columns belonging to `stage.active_tref_quals` via `inlined_tref_map`
/// and post-`SetOp` wildcard-materialized columns belonging to `stage.setop_wc_owners`).
fn Planner::lookup_stage_source_col(
  self : Planner,
  stage : StageState,
  cid : Int32,
) -> SourceColInfo? {
  match stage.source_cols.get(cid) {
    Some(info) => Some(info)
    None =>
      match self.query.column_meta(cid) {
        Some(meta) =>
          match meta.origin {
            TableColumn(table_id, tref_id, col_name) if !col_name.is_empty() => {
              let resolved_tid = resolve_inlined_tref_id(
                tref_id,
                stage.inlined_tref_map,
              )
              match stage.active_tref_quals.get(resolved_tid) {
                Some(qual) => {
                  let aff : SqliteAffinityProv = match
                    self.query.table_decl(table_id) {
                    Some(decl) =>
                      self.decl_wildcard_col_affinity(decl, col_name)
                    None => Unknown
                  }
                  Some({
                    phys_name: col_name,
                    table_qualifier: qual,
                    skip_when_wildcard_selected: false,
                    owner_tref_id: Some(resolved_tid),
                    lost_affinity: false,
                    affinity_prov: aff,
                    collation_prov: HasCollation,
                  })
                }
                None => None
              }
            }
            SetOp(_, _, _) =>
              match meta.name {
                Some(col_name) if !col_name.is_empty() &&
                  !stage.setop_wc_owners.is_empty() => {
                  for wc_cid, synth_tid in stage.setop_wc_owners {
                    if self.cid_matches_setop_wildcard(stage, cid, wc_cid) {
                      match stage.active_tref_quals.get(synth_tid) {
                        Some(qual) =>
                          return Some({
                            phys_name: col_name,
                            table_qualifier: qual,
                            skip_when_wildcard_selected: false,
                            owner_tref_id: Some(synth_tid),
                            lost_affinity: false,
                            affinity_prov: Unknown,
                            collation_prov: HasCollation,
                          })
                        None => ()
                      }
                    }
                  }
                  None
                }
                _ => None
              }
            _ => None
          }
        None => None
      }
  }
}

///|
/// Build an `ExprRenderCtx` for `stage` binding source columns to `Source(phys_name, table_qual)`,
/// scalar/aggregate computes to `Inline(comp.expr)`, and atomic window computes to `InlineWindow(comp)`.
fn Planner::build_stage_expr_ctx(
  self : Planner,
  stage : StageState,
  extra_cids : Array[Int32],
  order_by_aliases : Map[String, Array[Int32]]?,
  order_by_has_wildcard : Bool,
  qualify_source_cols : Bool,
  allow_aggregates : Bool,
  allow_windows : Bool,
  context~ : ExprContext = Scalar,
) -> ExprRenderCtx {
  let bindings : Map[Int32, ColBinding] = Map([])
  for cid, info in stage.source_cols {
    bindings.set(cid, Source(info.phys_name, info.table_qualifier))
  }
  for cid, comp in stage.stage_computes {
    bindings.set(cid, Inline(comp.expr))
  }
  for cid, comp in stage.window_computes {
    bindings.set(cid, InlineWindow(comp))
  }
  if allow_aggregates {
    for cid, comp in stage.agg_computes {
      bindings.set(cid, Inline(comp.expr))
    }
    for cid, comp in stage.post_agg_computes {
      bindings.set(cid, Inline(comp.expr))
    }
  }
  // Ensure any wildcard-origin TableColumn referenced in `extra_cids` is bound too.
  for cid in extra_cids {
    if !bindings.contains(cid) {
      match self.lookup_stage_source_col(stage, cid) {
        Some(info) =>
          bindings.set(cid, Source(info.phys_name, info.table_qualifier))
        None => ()
      }
    }
  }
  // Also scan `query.columns` for any TableColumn belonging to `active_tref_quals`
  // (resolved through `inlined_tref_map`) and any `SetOp`-origin column owned by `setop_wc_owners`
  // so deeply nested inlined expressions find their source columns.
  if !stage.active_tref_quals.is_empty() {
    for meta in self.query.columns {
      if !bindings.contains(meta.id) {
        match meta.origin {
          TableColumn(_, tref_id, col_name) if !col_name.is_empty() => {
            let resolved_tid = resolve_inlined_tref_id(
              tref_id,
              stage.inlined_tref_map,
            )
            match stage.active_tref_quals.get(resolved_tid) {
              Some(qual) => bindings.set(meta.id, Source(col_name, qual))
              None => ()
            }
          }
          SetOp(_, _, _) if !stage.setop_wc_owners.is_empty() =>
            match meta.name {
              Some(col_name) if !col_name.is_empty() =>
                for wc_cid, synth_tid in stage.setop_wc_owners {
                  if self.cid_matches_setop_wildcard(stage, meta.id, wc_cid) {
                    match stage.active_tref_quals.get(synth_tid) {
                      Some(qual) => {
                        bindings.set(meta.id, Source(col_name, qual))
                        break
                      }
                      None => ()
                    }
                  }
                }
              _ => ()
            }
          _ => ()
        }
      }
    }
  }
  let source_is_materialized = (
      self.dialect == Sqlite && stage.unmat_sstring_source == NoUnmatSString
    ) ||
    (
      stage.unmat_sstring_source == CoroutineUnmatSString &&
      stage.joins.is_empty()
    )
  let eff_sstring_source_cids : Map[Int32, Bool] = if source_is_materialized {
    Map([])
  } else {
    self.sstring_source_cids
  }
  {
    query: self.query,
    dialect: self.dialect,
    policy: self.policy,
    bindings,
    qualify_source_cols,
    allow_aggregates,
    allow_windows,
    order_by_aliases,
    order_by_has_wildcard,
    expanding_cids: [],
    known_float_cids: self.known_float_cids,
    sstring_source_cids: eff_sstring_source_cids,
    non_numeric_cids: self.non_numeric_cids,
    case_depth: 0,
    context,
    validate_only: false,
    budget: self.budget,
  }
}

///|
/// Resolve the underlying active `TableRef.id` owning a wildcard `cid` in `stage`.
fn Planner::resolve_wildcard_tref_id(
  self : Planner,
  stage : StageState,
  wc_cid : Int32,
) -> Int32? {
  let raw_tid : Int32? = match stage.wildcard_cids.get(wc_cid) {
    Some(tid) => Some(tid)
    None =>
      match self.query.column_meta(wc_cid) {
        Some(meta) =>
          match meta.origin {
            TableWildcard(_, tref_id) => Some(tref_id)
            _ => None
          }
        None => None
      }
  }
  match raw_tid {
    Some(tid) => Some(resolve_inlined_tref_id(tid, stage.inlined_tref_map))
    None => None
  }
}

///|
/// Verify that an open-wildcard CTE split on a multi-table (`!stage.joins.is_empty()`) stage
/// has no live column (directly or transitively through chained `stage.stage_computes`)
/// originating from any joined table other than `wc_tref_id` (and no other `TableWildcard`).
/// Uses a worklist with cycle protection (`visited`) so arbitrary compute chains are checked cleanly.
fn Planner::check_open_multi_table_split_safe(
  self : Planner,
  stage : StageState,
  root_cids : Array[Int32],
  wc_cid : Int32,
  wc_tref_id : Int32,
  skip_cids : Map[Int32, Bool],
  span : @syntax.Span,
) -> Result[Unit, SqlError] {
  if stage.joins.is_empty() {
    return Ok(())
  }
  let worklist : Array[Int32] = []
  let visited : Map[Int32, Bool] = Map([])
  for cid in root_cids {
    if !visited.contains(cid) {
      visited.set(cid, true)
      worklist.push(cid)
    }
  }
  let mut idx : Int32 = 0
  while idx < worklist.length() {
    let cid = worklist[idx]
    idx += 1
    if cid == wc_cid || skip_cids.contains(cid) {
      continue
    }
    if self.is_wildcard_cid(cid) {
      return Err(
        SqlError::new(
          UnsupportedFeature,
          "cannot split an open-wildcard CTE across a multi-table `join` while another table wildcard remains live",
          span,
          hint="close the schema with an explicit `select { ... }` without wildcards",
        ),
      )
    }
    match stage.window_computes.get(cid) {
      Some(comp) => {
        let refs : Array[Int32] = []
        let rseen : Map[Int32, Bool] = Map([])
        collect_expr_cids(comp.expr, refs, rseen)
        for rcid in refs {
          if !visited.contains(rcid) {
            visited.set(rcid, true)
            worklist.push(rcid)
          }
        }
        match comp.window {
          Some(win) => {
            for pcid in win.partition {
              if !visited.contains(pcid) {
                visited.set(pcid, true)
                worklist.push(pcid)
              }
            }
            for cs in win.sort {
              if !visited.contains(cs.column) {
                visited.set(cs.column, true)
                worklist.push(cs.column)
              }
            }
            match win.frame {
              Some(wf) => {
                match wf.start {
                  Some(se) => {
                    let srefs : Array[Int32] = []
                    let sseen : Map[Int32, Bool] = Map([])
                    collect_expr_cids(se, srefs, sseen)
                    for rcid in srefs {
                      if !visited.contains(rcid) {
                        visited.set(rcid, true)
                        worklist.push(rcid)
                      }
                    }
                  }
                  None => ()
                }
                match wf.end {
                  Some(ee) => {
                    let erefs : Array[Int32] = []
                    let eseen : Map[Int32, Bool] = Map([])
                    collect_expr_cids(ee, erefs, eseen)
                    for rcid in erefs {
                      if !visited.contains(rcid) {
                        visited.set(rcid, true)
                        worklist.push(rcid)
                      }
                    }
                  }
                  None => ()
                }
              }
              None => ()
            }
          }
          None => ()
        }
        continue
      }
      None => ()
    }
    match stage.stage_computes.get(cid) {
      Some(comp) => {
        let refs : Array[Int32] = []
        let rseen : Map[Int32, Bool] = Map([])
        collect_expr_cids(comp.expr, refs, rseen)
        for rcid in refs {
          if !visited.contains(rcid) {
            visited.set(rcid, true)
            worklist.push(rcid)
          }
        }
        continue
      }
      None => ()
    }
    match self.lookup_stage_source_col(stage, cid) {
      Some(info) =>
        match info.owner_tref_id {
          Some(tid) if resolve_inlined_tref_id(tid, stage.inlined_tref_map) ==
            wc_tref_id => ()
          _ =>
            return Err(
              SqlError::new(
                UnsupportedFeature,
                "cannot split an open-wildcard CTE across a multi-table `join` while columns from other joined tables remain live",
                span,
                hint="close the schema with an explicit `select { ... }` without wildcards",
              ),
            )
        }
      None =>
        match self.query.column_meta(cid) {
          Some(meta) =>
            match meta.origin {
              TableColumn(_, tref_id, _) =>
                if resolve_inlined_tref_id(tref_id, stage.inlined_tref_map) !=
                  wc_tref_id {
                  return Err(
                    SqlError::new(
                      UnsupportedFeature,
                      "cannot split an open-wildcard CTE across a multi-table `join` while columns from other joined tables remain live",
                      meta.span,
                      hint="close the schema with an explicit `select { ... }` without wildcards",
                    ),
                  )
                }
              _ =>
                return Err(
                  SqlError::new(
                    UnsupportedFeature,
                    "cannot split an open-wildcard CTE across a multi-table `join` while columns outside the projected wildcard remain live",
                    meta.span,
                    hint="close the schema with an explicit `select { ... }` without wildcards",
                  ),
                )
            }
          None =>
            return Err(
              SqlError::new(
                InvalidIr,
                "column id \{cid} does not exist in Query.columns",
                span,
              ),
            )
        }
    }
  }
  Ok(())
}

///|
/// Compute the closed CTE projection list and any deferred window-dependent scalar
/// `stage_computes` for a closed CTE split projecting `target_cids`.
/// When any window in `stage.window_computes` is evaluated `>= 2` times across
/// `target_cids` (directly or transitively via `stage.stage_computes`), materialize
/// the underlying window computes + non-window leaves once into the CTE and defer
/// window-dependent `stage_computes` to the outer stage so every `OVER (...)` runs once.
fn compute_closed_cte_window_split(
  stage : StageState,
  dialect : Dialect,
  target_cids : Array[Int32],
) -> (Array[Int32], Map[Int32, @rq.Compute]) {
  let mut has_shared_window = false
  if !stage.window_computes.is_empty() {
    let win_uses : Map[Int32, Int32] = Map([])
    let root_weights : Map[Int32, Int32] = Map([])
    for cid in target_cids {
      root_weights.set(cid, sat_add_pos(root_weights.get(cid).unwrap_or(0), 1))
    }
    let _ = count_stage_window_uses_batch(
      stage, dialect, root_weights, win_uses,
    )
    for _, cnt in win_uses {
      if cnt >= 2 {
        has_shared_window = true
        break
      }
    }
  }
  let cte_proj_cids : Array[Int32] = []
  let next_deferred_computes : Map[Int32, @rq.Compute] = Map([])
  if has_shared_window {
    let proj_seen : Map[Int32, Bool] = Map([])
    let defer_visited : Map[Int32, Bool] = Map([])
    let worklist : Array[Int32] = []
    for cid in target_cids {
      worklist.push(cid)
    }
    // Walk in left-to-right order by using index cursor.
    let mut cursor : Int32 = 0
    while cursor < worklist.length() {
      let cid = worklist[cursor]
      cursor += 1
      if stage.stage_computes.contains(cid) &&
        !stage.window_computes.contains(cid) &&
        depends_on_window(stage, cid) {
        if !defer_visited.contains(cid) {
          defer_visited.set(cid, true)
          let comp = stage.stage_computes.get(cid).unwrap()
          next_deferred_computes.set(cid, comp)
          let refs : Array[Int32] = []
          let rseen : Map[Int32, Bool] = Map([])
          collect_expr_cids(comp.expr, refs, rseen)
          for rcid in refs {
            worklist.push(rcid)
          }
        }
      } else if !proj_seen.contains(cid) {
        proj_seen.set(cid, true)
        cte_proj_cids.push(cid)
      }
    }
  } else {
    for cid in target_cids {
      cte_proj_cids.push(cid)
    }
  }
  (cte_proj_cids, next_deferred_computes)
}

///|
/// Reject hand-crafted open-wildcard `Select` transforms that duplicate a wildcard
/// or duplicate a live window-dependent `cid` alongside a wildcard.
fn Planner::check_open_select_no_dup_window_or_wc(
  self : Planner,
  stage : StageState,
  transforms : Array[@rq.Transform],
  from_idx : Int32,
  span : @syntax.Span,
) -> Result[Unit, SqlError] {
  for i in from_idx..<transforms.length() {
    match transforms[i] {
      Select(scids) => {
        let mut wc_cnt : Int32 = 0
        let seen_win : Map[Int32, Bool] = Map([])
        for cid in scids {
          if self.is_wildcard_cid(cid) {
            wc_cnt += 1
            if wc_cnt >= 2 {
              return Err(
                SqlError::new(
                  UnsupportedFeature,
                  "cannot split a CTE projecting multiple table wildcards (`t1.*, t2.*`)",
                  span,
                  hint="close the schema with an explicit `select { ... }`",
                ),
              )
            }
          } else if depends_on_window(stage, cid) {
            if seen_win.contains(cid) {
              return Err(
                SqlError::new(
                  UnsupportedFeature,
                  "cannot split an open-wildcard CTE with duplicate window column cid \{cid} in `Select`",
                  span,
                  hint="close the schema with an explicit `select { ... }`",
                ),
              )
            }
            seen_win.set(cid, true)
          }
        }
        break
      }
      SetOp(_, _, _, _) => break
      _ => ()
    }
  }
  Ok(())
}

///|
/// Build the structured target diagnostic for an overwrite that must keep an
/// open wildcard: the old field stays inside `*` and shadows the new value.
fn Planner::schema_required_overwrite_error(
  self : Planner,
  field_name : String,
  span : @syntax.Span,
) -> SqlError {
  SqlError::new(
    SchemaRequiredForOverwrite,
    "cannot safely overwrite field '\{field_name}' after an open wildcard on target \{self.dialect.as_str()}: the old field remains inside `*` and would shadow the new value because the relation's complete field set is unknown",
    span,
    hint="supply the relation schema with `--schema-json`, or close the projection with an explicit column list (or rename the overwritten field)",
  )
}

///|
/// - B6 `allow_aggregates` context guardrails.
fn Planner::render_stage_select(
  self : Planner,
  stage : StageState,
  select_cids : Array[Int32],
  emit_order_by : Bool,
  is_cte : Bool,
  force_alias_extra_singles : Bool,
  append_global_agg_guard : Bool,
  extra_rank_proj : (String, Int32)?,
  span : @syntax.Span,
) -> Result[(SqlSelect, Array[CtePosCol?], String?), SqlError] {
  let stage = match
    self.maybe_pin_unmat_sstring_source(stage, select_cids, emit_order_by, span) {
    Ok(s) => s
    Err(e) => return Err(e)
  }
  let is_multi_table = !stage.joins.is_empty()
  // Determine which owning `TableRef.id`s have a `Wildcard` selected in `select_cids`.
  let selected_wc_trefs : Map[Int32, Bool] = Map([])
  let mut select_has_wildcard = false
  let mut wc_count : Int32 = 0
  for cid in select_cids {
    if self.is_wildcard_cid(cid) {
      select_has_wildcard = true
      wc_count += 1
      match self.resolve_wildcard_tref_id(stage, cid) {
        Some(tid) => selected_wc_trefs.set(tid, true)
        None => ()
      }
    }
  }
  if is_cte && wc_count >= 2 {
    return Err(
      SqlError::new(
        UnsupportedFeature,
        "CTE cannot project multiple table wildcards (`t1.*, t2.*`)",
        span,
        hint="close the schema with an explicit `select { ... }`",
      ),
    )
  }
  let has_windows = !stage.window_computes.is_empty()
  // ClickHouse exposes SELECT aliases globally (including within SELECT and WHERE),
  // so pre-collect output alias names to qualify colliding source columns and prevent CYCLIC_ALIASES.
  let ch_pre_alias_map : Map[String, Array[Int32]]? = if self.dialect ==
    Clickhouse {
    let m : Map[String, Array[Int32]] = Map([])
    let add_ch_alias = fn(name : String, cid : Int32) -> Unit {
      let key = ascii_to_lower(name)
      match m.get(key) {
        Some(arr) => arr.push(cid)
        None => m.set(key, [cid])
      }
    }
    for cid in select_cids {
      if self.is_wildcard_cid(cid) {
        continue
      }
      let comp_opt : @rq.Compute? = match stage.post_agg_computes.get(cid) {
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
      match comp_opt {
        Some(comp) =>
          match comp.name {
            Some(n) if !n.is_empty() => add_ch_alias(n, cid)
            _ => ()
          }
        None =>
          match self.query.column_meta(cid) {
            Some(meta) =>
              match meta.name {
                Some(n) if !n.is_empty() => add_ch_alias(n, cid)
                _ =>
                  match self.lookup_stage_source_col(stage, cid) {
                    Some(info) => add_ch_alias(info.phys_name, cid)
                    None => ()
                  }
              }
            None => ()
          }
      }
    }
    Some(m)
  } else {
    None
  }
  let select_ctx = self.build_stage_expr_ctx(
    stage,
    select_cids,
    ch_pre_alias_map,
    self.dialect == Clickhouse && select_has_wildcard,
    is_multi_table,
    stage.has_aggregate,
    has_windows,
  )
  let items : Array[SqlSelectItem] = []
  // Parallel to `items`: `true` marks a synthesized internal helper projection
  // (rank / hidden sort / forced-alias derived or window column) that is only
  // plumbing for downstream stages, never an explicit user-visible output name.
  let helper_flags : Array[Bool] = []
  let push_item = fn(item : SqlSelectItem, is_helper : Bool) -> Unit {
    items.push(item)
    helper_flags.push(is_helper)
  }
  let pos_cols : Array[CtePosCol?] = []
  let used_cte_names : Map[String, Bool] = Map([])
  // Collect known base/inherited column names belonging to selected wildcard tref(s)
  // so open-`*` CTEs downgrade colliding derived/window aliases (e.g. `dept = amount`,
  // `amount = sum amount`) to `_expr_k` instead of creating duplicate columns in the CTE.
  let wc_base_col_names : Map[String, Bool] = Map([])
  if is_cte && select_has_wildcard {
    for _, info in stage.source_cols {
      match info.owner_tref_id {
        Some(tid) if selected_wc_trefs.contains(
            resolve_inlined_tref_id(tid, stage.inlined_tref_map),
          ) => wc_base_col_names.set(ascii_to_lower(info.phys_name), true)
        _ => ()
      }
    }
    for meta in self.query.columns {
      match meta.origin {
        TableColumn(_, tref_id, col_name) if !col_name.is_empty() &&
          selected_wc_trefs.contains(
            resolve_inlined_tref_id(tref_id, stage.inlined_tref_map),
          ) => wc_base_col_names.set(ascii_to_lower(col_name), true)
        SetOp(_, _, _) if !stage.setop_wc_owners.is_empty() =>
          match meta.name {
            Some(col_name) if !col_name.is_empty() =>
              for wc_cid, synth_tid in stage.setop_wc_owners {
                if selected_wc_trefs.contains(synth_tid) &&
                  self.cid_matches_setop_wildcard(stage, meta.id, wc_cid) {
                  wc_base_col_names.set(ascii_to_lower(col_name), true)
                  break
                }
              }
            _ => ()
          }
        _ => ()
      }
    }
  }
  // Pre-collect all real column names referenced in `query.columns` (case-insensitive)
  // so synthesized internal aliases (`_expr_N` / `_mp_expr_N`) never collide with existing
  // base-table columns or explicit output aliases in either CTE or final SELECT stages.
  let reserved_internal_names = self.collect_reserved_internal_names()
  // SQLite renames duplicate `SELECT` output names with `:N`; if an explicit
  // input reference is `_mp_expr_k:N`, a fresh open-CTE helper named
  // `_mp_expr_k` projected before `*` would shift the historical names and
  // rebind that reference. Reserve the family root as well (SQLite only).
  if is_cte && select_has_wildcard && self.dialect == Sqlite {
    reserve_sqlite_open_helper_family_roots(reserved_internal_names)
  }
  let alloc_cte_internal = fn() -> String {
    if is_cte && select_has_wildcard {
      self.alloc_open_cte_col_name(used_cte_names, reserved_internal_names)
    } else {
      self.alloc_internal_col_name(used_cte_names, reserved_internal_names)
    }
  }
  // Track `SELECT` output aliases for `ORDER BY`/`GROUP BY`/`HAVING` alias-capture detection.
  let select_alias_map : Map[String, Array[Int32]] = Map([])
  let cid_to_output_alias : Map[Int32, String] = Map([])
  let record_output_alias = fn(alias_name : String, cid : Int32) -> Unit {
    let key = ascii_to_lower(alias_name)
    match select_alias_map.get(key) {
      Some(arr) => arr.push(cid)
      None => select_alias_map.set(key, [cid])
    }
    if !cid_to_output_alias.contains(cid) {
      cid_to_output_alias.set(cid, alias_name)
    }
  }
  if is_cte && select_cids.is_empty() && extra_rank_proj is None {
    // Row-existence CTE split (e.g. `take 5 | aggregate { count this }` or nested `group | aggregate { count this }`).
    let guard_name = self.alloc_internal_col_name(
      used_cte_names, reserved_internal_names,
    )
    let q_guard = match self.quote_ident(guard_name, span) {
      Ok(q) => q
      Err(e) => return Err(e)
    }
    if stage.has_aggregate && stage.group_by.is_empty() {
      push_item(Expr("COUNT(*)", Some(q_guard)), true)
    } else {
      push_item(Expr("1", Some(q_guard)), true)
    }
  }
  // Exact known field names physically exposed by wildcard items emitted
  // earlier in this SELECT list. A later explicit item with the same output
  // name after such a wildcard cannot be represented safely while the
  // wildcard's complete field set is unknown: SQL would keep the old field
  // first under that name and shadow the new value (Batch 1D).
  let emitted_wc_known_fields : Map[String, Bool] = Map([])
  let emitted_wc_inst_cache : Map[String, Array[String]] = Map([])
  let emitted_wc_cid_cache : Map[Int32, Array[String]] = Map([])
  let emitted_wc_visiting : Map[String, Bool] = Map([])
  for cid in select_cids {
    let meta = match self.require_column_meta(cid, span) {
      Ok(m) => m
      Err(e) => return Err(e)
    }
    if self.is_wildcard_cid(cid) {
      let wc_qual : String? = match self.resolve_wildcard_tref_id(stage, cid) {
        Some(resolved_tid) => stage.active_tref_quals.get(resolved_tid)
        None => None
      }
      match wc_qual {
        None =>
          return Err(
            SqlError::new(
              InvalidIr,
              "wildcard cid \{cid} is not in scope in the current SQL stage",
              meta.span,
            ),
          )
        Some(q_alias) =>
          // Oracle forbids unqualified `*` when combined with any additional projected item.
          if is_multi_table ||
            (
              self.dialect == Oracle &&
              (select_cids.length() > 1 || extra_rank_proj is Some(_))
            ) {
            items.push(TableWildcard(q_alias))
            helper_flags.push(false)
          } else {
            items.push(Wildcard)
            helper_flags.push(false)
          }
      }
      for field_name in self.known_wildcard_cid_field_names(
        cid,
        emitted_wc_inst_cache,
        emitted_wc_cid_cache,
        emitted_wc_visiting,
      ) {
        if !field_name.is_empty() {
          emitted_wc_known_fields.set(field_name, true)
        }
      }
      pos_cols.push(None)
      continue
    }
    // Check if `cid` is a post-aggregate, aggregate, window, or stage scalar `Compute`.
    let comp_opt : @rq.Compute? = match stage.post_agg_computes.get(cid) {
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
    match comp_opt {
      Some(comp) => {
        let rendered = match comp.window {
          Some(_) =>
            match render_window_compute(comp, select_ctx) {
              Ok(r) => r
              Err(e) => return Err(e)
            }
          None =>
            match render_expr(comp.expr, select_ctx) {
              Ok(r) => r
              Err(e) => return Err(e)
            }
        }
        let mut target_is_helper = false
        let target_name : String? = if is_cte {
          if force_alias_extra_singles && select_has_wildcard {
            target_is_helper = true
            Some(alloc_cte_internal())
          } else {
            match comp.name {
              Some(n) if !n.is_empty() &&
                !used_cte_names.contains(ascii_to_lower(n)) &&
                !(select_has_wildcard &&
                wc_base_col_names.contains(ascii_to_lower(n))) => {
                used_cte_names.set(ascii_to_lower(n), true)
                Some(n)
              }
              _ => {
                target_is_helper = true
                Some(alloc_cte_internal())
              }
            }
          }
        } else {
          match comp.name {
            Some(n) => {
              if !n.is_empty() {
                used_cte_names.set(ascii_to_lower(n), true)
              }
              Some(n)
            }
            None =>
              if comp.window is None &&
                is_bare_source_col_ref(comp.expr, select_ctx.bindings, []) {
                target_is_helper = true
                Some(
                  self.alloc_internal_col_name(
                    used_cte_names, reserved_internal_names,
                  ),
                )
              } else {
                None
              }
          }
        }
        match target_name {
          Some(out_name) => {
            if !target_is_helper && emitted_wc_known_fields.contains(out_name) {
              return Err(
                self.schema_required_overwrite_error(out_name, meta.span),
              )
            }
            let q_alias = match self.quote_ident(out_name, comp.span) {
              Ok(q) => q
              Err(e) => return Err(e)
            }
            // Omit redundant `AS` if `comp.expr` is a direct `ColumnRef` rendering identically.
            let is_redundant_alias = match (comp.window, comp.expr.kind) {
              (None, ColumnRef(_)) => rendered.sql == q_alias
              _ => false
            }
            if is_redundant_alias {
              push_item(Expr(rendered.sql, None), target_is_helper)
            } else {
              push_item(Expr(rendered.sql, Some(q_alias)), target_is_helper)
            }
            record_output_alias(out_name, cid)
            let (aff_p, coll_p, lost_a) = self.stage_col_provenance(
              stage,
              cid,
              comp.span,
            )
            pos_cols.push(
              Some({
                phys_name: out_name,
                projected_with_wildcard_same_name: select_has_wildcard &&
                !force_alias_extra_singles,
                lost_affinity: lost_a,
                affinity_prov: aff_p,
                collation_prov: coll_p,
              }),
            )
          }
          None => {
            push_item(Expr(rendered.sql, None), target_is_helper)
            pos_cols.push(None)
          }
        }
        continue
      }
      None => ()
    }
    // Otherwise `cid` must be a concrete source column exposed by `stage`.
    let src_info = match self.lookup_stage_source_col(stage, cid) {
      Some(info) => info
      None =>
        return Err(
          SqlError::new(
            InvalidIr,
            "selected column cid \{cid} is not in scope in the current SQL stage",
            meta.span,
          ),
        )
    }
    // Wildcard deduplication: skip unmodified CTE column already covered by the same `tref`'s `*`
    // (including base-column-colliding computes downgraded to `_expr_k` inside an open-`*` CTE;
    // explicit outer renames create a fresh `Compute` cid handled in the `comp_opt` branch above).
    if (!is_cte || !force_alias_extra_singles) &&
      src_info.skip_when_wildcard_selected {
      let same_tref_wc = match src_info.owner_tref_id {
        Some(tid) =>
          selected_wc_trefs.contains(
            resolve_inlined_tref_id(tid, stage.inlined_tref_map),
          )
        None => false
      }
      if same_tref_wc {
        pos_cols.push(
          Some({
            phys_name: src_info.phys_name,
            projected_with_wildcard_same_name: true,
            lost_affinity: src_info.lost_affinity,
            affinity_prov: src_info.affinity_prov,
            collation_prov: src_info.collation_prov,
          }),
        )
        continue
      }
    }
    let q_phys = match self.quote_ident(src_info.phys_name, meta.span) {
      Ok(q) => q
      Err(e) => return Err(e)
    }
    let col_expr_sql = if (
        is_multi_table ||
        (
          self.dialect == Clickhouse &&
          needs_order_by_qualification(select_ctx, src_info.phys_name, cid)
        )
      ) &&
      !src_info.table_qualifier.is_empty() {
      src_info.table_qualifier + "." + q_phys
    } else {
      q_phys
    }
    let mut out_is_helper = false
    let desired_name : String? = if is_cte {
      if force_alias_extra_singles && select_has_wildcard {
        out_is_helper = true
        Some(alloc_cte_internal())
      } else {
        let preferred = match meta.name {
          Some(n) if !n.is_empty() => n
          _ => src_info.phys_name
        }
        if !preferred.is_empty() &&
          !used_cte_names.contains(ascii_to_lower(preferred)) {
          used_cte_names.set(ascii_to_lower(preferred), true)
          Some(preferred)
        } else {
          out_is_helper = true
          Some(alloc_cte_internal())
        }
      }
    } else {
      match meta.name {
        Some(n) if !n.is_empty() => used_cte_names.set(ascii_to_lower(n), true)
        _ =>
          if !src_info.phys_name.is_empty() {
            used_cte_names.set(ascii_to_lower(src_info.phys_name), true)
          }
      }
      meta.name
    }
    match desired_name {
      Some(out_name) => {
        let same_direct_field = match src_info.owner_tref_id {
          Some(tid) =>
            selected_wc_trefs.contains(
                resolve_inlined_tref_id(tid, stage.inlined_tref_map),
              ) &&
              out_name == src_info.phys_name
          None => false
        }
        if !out_is_helper && !same_direct_field &&
          emitted_wc_known_fields.contains(out_name) {
          return Err(
            self.schema_required_overwrite_error(out_name, meta.span),
          )
        }
        let q_out = match self.quote_ident(out_name, meta.span) {
          Ok(q) => q
          Err(e) => return Err(e)
        }
        if out_name == src_info.phys_name {
          push_item(Expr(col_expr_sql, None), out_is_helper)
        } else {
          push_item(Expr(col_expr_sql, Some(q_out)), out_is_helper)
        }
        record_output_alias(out_name, cid)
        pos_cols.push(
          Some({
            phys_name: out_name,
            projected_with_wildcard_same_name: select_has_wildcard &&
            !force_alias_extra_singles,
            lost_affinity: src_info.lost_affinity,
            affinity_prov: src_info.affinity_prov,
            collation_prov: src_info.collation_prov,
          }),
        )
      }
      None => {
        push_item(Expr(col_expr_sql, None), out_is_helper)
        record_output_alias(src_info.phys_name, cid)
        pos_cols.push(
          Some({
            phys_name: src_info.phys_name,
            projected_with_wildcard_same_name: select_has_wildcard &&
            !force_alias_extra_singles,
            lost_affinity: src_info.lost_affinity,
            affinity_prov: src_info.affinity_prov,
            collation_prov: src_info.collation_prov,
          }),
        )
      }
    }
  }
  // B4.2: inside a CTE splitting a 0-key global aggregate with no aggregate call / SString
  // in `select_cids`, append `COUNT(*) AS _expr_k` so empty and non-empty inputs yield 1 row.
  if append_global_agg_guard &&
    stage.has_aggregate &&
    stage.group_by.is_empty() &&
    !select_cids.is_empty() {
    let mut has_agg = false
    for cid in select_cids {
      if expr_contains_aggregate_or_sstring(
          { kind: ColumnRef(cid), span, },
          select_ctx.bindings,
          [],
        ) {
        has_agg = true
        break
      }
    }
    if !has_agg {
      let guard_name = self.alloc_internal_col_name(
        used_cte_names, reserved_internal_names,
      )
      let q_guard = match self.quote_ident(guard_name, span) {
        Ok(q) => q
        Err(e) => return Err(e)
      }
      push_item(Expr("COUNT(*)", Some(q_guard)), true)
    }
  }
  // Optional synthesized rank column (`ROW_NUMBER() OVER (...) AS _expr_k` or `_mp_expr_k`
  // when isolated inside an open-`*` CTE) for partitioned `take`.
  let mut extra_rank_phys : String? = None
  match extra_rank_proj {
    Some((rank_sql, rank_cid)) => {
      let rank_name = alloc_cte_internal()
      let q_rank = match self.quote_ident(rank_name, span) {
        Ok(q) => q
        Err(e) => return Err(e)
      }
      push_item(Expr(rank_sql, Some(q_rank)), true)
      record_output_alias(rank_name, rank_cid)
      extra_rank_phys = Some(rank_name)
    }
    None => ()
  }
  if items.is_empty() {
    return Err(
      SqlError::new(
        InvalidIr,
        "SELECT projection resolved to an empty column list",
        span,
      ),
    )
  }
  // Determine whether `stage.qualifies` has any live window function in `SELECT` or `QUALIFY`.
  // BigQuery forbids `QUALIFY` when an analytic function appears ONLY in `ORDER BY` (and folding
  // `QUALIFY` into `WHERE` would alter window inputs). Inside closed CTEs, project window-dependent
  // `ORDER BY` expressions as hidden columns (`pos_cols` unchanged); if no live window exists
  // anywhere (neither SELECT, QUALIFY, nor ORDER BY), safely fold `stage.qualifies` into `WHERE`.
  let mut has_live_window_in_stage = extra_rank_proj is Some(_)
  if !has_live_window_in_stage && !stage.window_computes.is_empty() {
    for cid in select_cids {
      if depends_on_window(stage, cid) {
        has_live_window_in_stage = true
        break
      }
    }
    if !has_live_window_in_stage {
      for pred in stage.qualifies {
        if expr_depends_on_window(stage, pred) {
          has_live_window_in_stage = true
          break
        }
      }
    }
  }
  if !has_live_window_in_stage &&
    !stage.qualifies.is_empty() &&
    !stage.window_computes.is_empty() &&
    emit_order_by &&
    stage.distinct_on.is_empty() {
    let order_win_cids : Array[Int32] = []
    let ow_seen : Map[Int32, Bool] = Map([])
    for cs in stage.order_by {
      if depends_on_window(stage, cs.column) && !ow_seen.contains(cs.column) {
        ow_seen.set(cs.column, true)
        order_win_cids.push(cs.column)
      }
    }
    if !order_win_cids.is_empty() {
      if is_cte {
        let ow_ctx = self.build_stage_expr_ctx(
          stage,
          order_win_cids,
          ch_pre_alias_map,
          false,
          is_multi_table,
          stage.has_aggregate,
          true,
        )
        for ow_cid in order_win_cids {
          let ow_span = match self.query.column_meta(ow_cid) {
            Some(m) => m.span
            None => span
          }
          let rendered = match
            render_expr({ kind: ColumnRef(ow_cid), span: ow_span, }, ow_ctx) {
            Ok(r) => r
            Err(e) => return Err(e)
          }
          let hidden_name = alloc_cte_internal()
          let q_hidden = match self.quote_ident(hidden_name, ow_span) {
            Ok(q) => q
            Err(e) => return Err(e)
          }
          push_item(Expr(rendered.sql, Some(q_hidden)), true)
          record_output_alias(hidden_name, ow_cid)
        }
        if self.dialect == Oracle && items.length() > 1 {
          for idx in 0..<items.length() {
            if items[idx] is Wildcard {
              for cid in select_cids {
                if self.is_wildcard_cid(cid) {
                  match self.resolve_wildcard_tref_id(stage, cid) {
                    Some(tid) =>
                      match stage.active_tref_quals.get(tid) {
                        Some(q_alias) => items[idx] = TableWildcard(q_alias)
                        None => ()
                      }
                    None => ()
                  }
                  break
                }
              }
            }
          }
        }
        has_live_window_in_stage = true
      } else {
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "cannot apply post-window `filter` when a window expression is only referenced in `sort` while wildcard `*` remains open",
            span,
            hint="close the schema with an explicit `select { ... }`",
          ),
        )
      }
    }
  }
  let fold_qualifies_to_where = !stage.qualifies.is_empty() &&
    !has_live_window_in_stage
  // Render `WHERE` predicates (aggregates strictly disallowed, B6; ClickHouse alias-capture protected).
  let eff_wheres : Array[@rq.Expr] = stage.wheres.copy()
  if fold_qualifies_to_where {
    for pred in stage.qualifies {
      eff_wheres.push(pred)
    }
  }
  let where_sqls : Array[String] = []
  if !eff_wheres.is_empty() {
    let where_cids : Array[Int32] = []
    let wseen : Map[Int32, Bool] = Map([])
    for pred in eff_wheres {
      collect_expr_cids(pred, where_cids, wseen)
    }
    let where_ctx = self.build_stage_expr_ctx(
      stage,
      where_cids,
      if self.dialect == Clickhouse {
        Some(select_alias_map)
      } else {
        None
      },
      self.dialect == Clickhouse && select_has_wildcard,
      is_multi_table,
      false,
      false,
      context=Predicate,
    )
    let multiple_wheres = eff_wheres.length() > 1
    for pred in eff_wheres {
      let r = match render_expr(pred, where_ctx) {
        Ok(v) => v
        Err(e) => return Err(e)
      }
      let w_sql = if multiple_wheres && r.prec < PREC_AND {
        "(" + r.sql + ")"
      } else {
        r.sql
      }
      where_sqls.push(w_sql)
    }
  }
  // Render `GROUP BY` (aggregates disallowed B6, Alias Capture protected, integer constants CAST-wrapped B5).
  let group_by_sqls : Array[String] = []
  if !stage.group_by.is_empty() {
    let group_ctx = self.build_stage_expr_ctx(
      stage,
      stage.group_by,
      Some(select_alias_map),
      select_has_wildcard,
      is_multi_table,
      false,
      false,
    )
    let cast_int_ty = match self.dialect {
      Generic => "INT"
      Sqlite => "INTEGER"
      Postgres | Duckdb | Ansi | Snowflake | Redshift | Glaredb => "BIGINT"
      Mysql => "SIGNED"
      Clickhouse => "Int64"
      Bigquery => "INT64"
      Mssql => "BIGINT"
      Oracle => "NUMBER(19)"
    }
    for pcid in stage.group_by {
      let meta = match self.require_column_meta(pcid, span) {
        Ok(m) => m
        Err(e) => return Err(e)
      }
      let r = match
        render_expr({ kind: ColumnRef(pcid), span: meta.span, }, group_ctx) {
        Ok(v) => v
        Err(e) => return Err(e)
      }
      let is_const_int = resolve_inline_const_int64(pcid, group_ctx.bindings, [])
        is Some(_) ||
        is_bare_signed_int_sql(r.sql)
      let gb_sql = if self.dialect == Mssql &&
        (is_const_int || stage_cid_is_pure_constant(stage, pcid, meta.span)) {
        // SQL Server rejects constant expressions in `GROUP BY` (Error 164); `(SELECT NULL)` is valid.
        "(SELECT NULL)"
      } else if is_const_int {
        "CAST(" + r.sql + " AS " + cast_int_ty + ")"
      } else {
        r.sql
      }
      group_by_sqls.push(gb_sql)
    }
  }
  // Render `HAVING` predicates (aggregates allowed, Alias Capture protected, multi-HAVING parens).
  let having_sqls : Array[String] = []
  if !stage.havings.is_empty() {
    let having_cids : Array[Int32] = []
    let hseen : Map[Int32, Bool] = Map([])
    for pred in stage.havings {
      collect_expr_cids(pred, having_cids, hseen)
    }
    let having_ctx = self.build_stage_expr_ctx(
      stage,
      having_cids,
      Some(select_alias_map),
      select_has_wildcard,
      is_multi_table,
      true,
      false,
      context=Predicate,
    )
    let multiple_havings = stage.havings.length() > 1
    for pred in stage.havings {
      let r = match render_expr(pred, having_ctx) {
        Ok(v) => v
        Err(e) => return Err(e)
      }
      let h_sql = if multiple_havings && r.prec < PREC_AND {
        "(" + r.sql + ")"
      } else {
        r.sql
      }
      having_sqls.push(h_sql)
    }
  }
  // Render `QUALIFY` predicates (DuckDB, BigQuery & Snowflake post-window filters, Alias Capture protected).
  let qualify_sqls : Array[String] = []
  if !stage.qualifies.is_empty() && !fold_qualifies_to_where {
    let qualify_cids : Array[Int32] = []
    let qseen : Map[Int32, Bool] = Map([])
    for pred in stage.qualifies {
      collect_expr_cids(pred, qualify_cids, qseen)
    }
    let qualify_ctx = self.build_stage_expr_ctx(
      stage,
      qualify_cids,
      Some(select_alias_map),
      select_has_wildcard,
      is_multi_table,
      stage.has_aggregate,
      true,
      context=Predicate,
    )
    let multiple_qualifies = stage.qualifies.length() > 1
    for pred in stage.qualifies {
      let r = match render_expr(pred, qualify_ctx) {
        Ok(v) => v
        Err(e) => return Err(e)
      }
      let q_sql = if multiple_qualifies && r.prec < PREC_AND {
        "(" + r.sql + ")"
      } else {
        r.sql
      }
      qualify_sqls.push(q_sql)
    }
  }
  // Render PostgreSQL `DISTINCT ON` + paired `ORDER BY`, or standard `ORDER BY` with Alias Capture protection.
  let distinct_on_sqls : Array[String] = []
  let order_items : Array[SqlOrderItem] = []
  if !stage.distinct_on.is_empty() {
    let d_cids : Array[Int32] = []
    for cid in stage.distinct_on {
      d_cids.push(cid)
    }
    for cs in stage.distinct_on_order {
      d_cids.push(cs.column)
    }
    let distinct_ctx = self.build_stage_expr_ctx(
      stage,
      d_cids,
      Some(select_alias_map),
      select_has_wildcard,
      is_multi_table,
      false,
      false,
    )
    let distinct_order_ctx = self.build_stage_expr_ctx(
      stage,
      d_cids,
      Some(select_alias_map),
      select_has_wildcard,
      is_multi_table,
      false,
      has_windows,
    )
    for dcid in stage.distinct_on {
      let meta = match self.require_column_meta(dcid, span) {
        Ok(m) => m
        Err(e) => return Err(e)
      }
      let r = match
        render_expr({ kind: ColumnRef(dcid), span: meta.span, }, distinct_ctx) {
        Ok(v) => v
        Err(e) => return Err(e)
      }
      distinct_on_sqls.push(r.sql)
    }
    for cs in stage.distinct_on_order {
      let meta = match self.require_column_meta(cs.column, span) {
        Ok(m) => m
        Err(e) => return Err(e)
      }
      let r = match
        render_expr(
          { kind: ColumnRef(cs.column), span: meta.span, },
          distinct_order_ctx,
        ) {
        Ok(v) => v
        Err(e) => return Err(e)
      }
      order_items.push({ sql: r.sql, direction: cs.direction, })
    }
  } else if emit_order_by && !stage.order_by.is_empty() {
    let sort_cids : Array[Int32] = []
    for cs in stage.order_by {
      sort_cids.push(cs.column)
    }
    let order_ctx = self.build_stage_expr_ctx(
      stage,
      sort_cids,
      Some(select_alias_map),
      select_has_wildcard,
      is_multi_table,
      stage.has_aggregate,
      has_windows,
    )
    for cs in stage.order_by {
      let meta = match self.require_column_meta(cs.column, span) {
        Ok(m) => m
        Err(e) => return Err(e)
      }
      // B1: disable bare output-alias reuse on multi-table `JOIN` stages to avoid SQLite
      // `ambiguous column name`; preserve Commit 3 single-table alias reuse otherwise.
      let mut used_alias : String? = None
      if !select_has_wildcard && !is_multi_table {
        match cid_to_output_alias.get(cs.column) {
          Some(out_alias) => {
            let key = ascii_to_lower(out_alias)
            match select_alias_map.get(key) {
              Some(owners) => {
                let mut all_same = !owners.is_empty()
                for owner in owners {
                  if owner != cs.column {
                    all_same = false
                    break
                  }
                }
                if all_same {
                  match self.quote_ident(out_alias, meta.span) {
                    Ok(q) => used_alias = Some(q)
                    Err(e) => return Err(e)
                  }
                }
              }
              None => ()
            }
          }
          None => ()
        }
      }
      let sort_sql = match used_alias {
        Some(q) => q
        None => {
          let r = match
            render_expr(
              { kind: ColumnRef(cs.column), span: meta.span, },
              order_ctx,
            ) {
            Ok(v) => v
            Err(e) => return Err(e)
          }
          r.sql
        }
      }
      order_items.push({ sql: sort_sql, direction: cs.direction, })
    }
  }
  let pagination : SqlPagination = match stage.take {
    Some(clause) => plan_pagination(clause, self.dialect)
    None => NoPagination
  }
  // SQLite names a `SELECT` result column after its alias and appends `:N` to later
  // duplicate names. In an open-wildcard CTE, projecting `*` before an internal helper
  // (`SELECT *, ROW_NUMBER() AS _mp_expr_k FROM ...`) lets a surviving historical helper
  // column of the same name inside the input relation keep `_mp_expr_k`, pushing the new
  // helper to `_mp_expr_k:1`; downstream `WHERE`/`ORDER BY` references to `_mp_expr_k`
  // then silently bind the stale value. Emit internal helper projections BEFORE the
  // wildcard so the new helper owns the expected name and SQLite renames the inherited
  // duplicate instead. Only `items` (physical SQL projection order) is reordered;
  // `pos_cols` stays aligned with the logical `select_cids` order.
  let final_items : Array[SqlSelectItem] = if is_cte &&
    select_has_wildcard &&
    self.dialect == Sqlite &&
    helper_flags.contains(true) {
    let reordered : Array[SqlSelectItem] = []
    for idx in 0..<items.length() {
      if helper_flags[idx] {
        reordered.push(items[idx])
      }
    }
    for idx in 0..<items.length() {
      if !helper_flags[idx] {
        reordered.push(items[idx])
      }
    }
    reordered
  } else {
    items
  }
  Ok(
    (
      {
        distinct_on: distinct_on_sqls,
        items: final_items,
        from: Some(stage.from_sql),
        joins: stage.joins.copy(),
        wheres: where_sqls,
        group_by: group_by_sqls,
        havings: having_sqls,
        qualifies: qualify_sqls,
        order_by: order_items,
        pagination,
      },
      pos_cols,
      extra_rank_phys,
    ),
  )
}

///|
/// Recursively check whether `expr` contains any raw `SString` after expanding all in-stage
/// compute maps (`post_agg_computes`, `agg_computes`, `window_computes` incl. `partition`/`sort`,
/// and `stage_computes`), cycle-safely.
fn stage_expr_contains_any_sstring(
  stage : StageState,
  expr : @rq.Expr,
  visited : Map[Int32, Bool],
) -> Bool {
  match expr.kind {
    SString(_) => true
    ColumnRef(cid) => {
      if visited.contains(cid) {
        return false
      }
      let comp_opt : @rq.Compute? = match stage.post_agg_computes.get(cid) {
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
      match comp_opt {
        Some(comp) => {
          visited.set(cid, true)
          let mut found = stage_expr_contains_any_sstring(
            stage,
            comp.expr,
            visited,
          )
          if !found {
            match comp.window {
              Some(win) => {
                for pcid in win.partition {
                  if stage_expr_contains_any_sstring(
                      stage,
                      { kind: ColumnRef(pcid), span: comp.span, },
                      visited,
                    ) {
                    found = true
                    break
                  }
                }
                if !found {
                  for cs in win.sort {
                    if stage_expr_contains_any_sstring(
                        stage,
                        { kind: ColumnRef(cs.column), span: comp.span, },
                        visited,
                      ) {
                      found = true
                      break
                    }
                  }
                }
              }
              None => ()
            }
          }
          found
        }
        None => false
      }
    }
    Unary(_, inner) | Cast(inner, _) =>
      stage_expr_contains_any_sstring(stage, inner, visited)
    Binary(_, l, r) =>
      stage_expr_contains_any_sstring(stage, l, visited) ||
      stage_expr_contains_any_sstring(stage, r, visited)
    BuiltinCall(_, args) | Array(args) => {
      for a in args {
        if stage_expr_contains_any_sstring(stage, a, visited) {
          return true
        }
      }
      false
    }
    Case(branches, otherwise) => {
      for br in branches {
        let (c, v) = br
        if stage_expr_contains_any_sstring(stage, c, visited) ||
          stage_expr_contains_any_sstring(stage, v, visited) {
          return true
        }
      }
      match otherwise {
        Some(o) => stage_expr_contains_any_sstring(stage, o, visited)
        None => false
      }
    }
    FString(parts) => {
      for p in parts {
        match p {
          Expr(e, _) =>
            if stage_expr_contains_any_sstring(stage, e, visited) {
              return true
            }
          Literal(_) => ()
        }
      }
      false
    }
    Range(s_opt, e_opt) => {
      let s_has = match s_opt {
        Some(s) => stage_expr_contains_any_sstring(stage, s, visited)
        None => false
      }
      let e_has = match e_opt {
        Some(e) => stage_expr_contains_any_sstring(stage, e, visited)
        None => false
      }
      s_has || e_has
    }
    Literal(_) | Param(_) => false
  }
}

///|
/// Check whether `stage` projects, filters, groups, or has `HAVING`/aggregate/window
/// expressions containing any raw `SString` on `cids`.
fn stage_projects_sstring(
  stage : StageState,
  cids : Array[Int32],
  span : @syntax.Span,
) -> Bool {
  if stage.has_join_on_sstring {
    return true
  }
  let visited : Map[Int32, Bool] = Map([])
  if stage.has_take {
    for cs in stage.order_by {
      if stage_expr_contains_any_sstring(
          stage,
          { kind: ColumnRef(cs.column), span, },
          visited,
        ) {
        return true
      }
    }
  }
  for pred in stage.wheres {
    if stage_expr_contains_any_sstring(stage, pred, visited) {
      return true
    }
  }
  for pred in stage.havings {
    if stage_expr_contains_any_sstring(stage, pred, visited) {
      return true
    }
  }
  for gcid in stage.group_by {
    if stage_expr_contains_any_sstring(
        stage,
        { kind: ColumnRef(gcid), span, },
        visited,
      ) {
      return true
    }
  }
  for cid in cids {
    if stage_expr_contains_any_sstring(
        stage,
        { kind: ColumnRef(cid), span, },
        visited,
      ) {
      return true
    }
  }
  false
}

///|
/// Compute `(affinity_prov, collation_prov, lost_affinity)` for `cid` in `stage`
/// (cycle-safe and DAG-memoized against diamond compute chains).
fn Planner::stage_col_provenance(
  self : Planner,
  stage : StageState,
  cid : Int32,
  span : @syntax.Span,
) -> (SqliteAffinityProv, SqliteCollationProv, Bool) {
  self.stage_col_provenance_inner(stage, cid, span, Map([]), Map([]), Map([]), [
    false,
  ])
}

///|
fn Planner::stage_col_provenance_inner(
  self : Planner,
  stage : StageState,
  cid : Int32,
  span : @syntax.Span,
  visiting : Map[Int32, Bool],
  memo : Map[Int32, (SqliteAffinityProv, SqliteCollationProv, Bool)],
  ss_visited : Map[Int32, Bool],
  hit_cycle : Array[Bool],
) -> (SqliteAffinityProv, SqliteCollationProv, Bool) {
  match memo.get(cid) {
    Some(v) => return v
    None => ()
  }
  if visiting.contains(cid) {
    hit_cycle[0] = true
    return (Unknown, NoCollation, false)
  }
  let comp_opt : @rq.Compute? = match stage.post_agg_computes.get(cid) {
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
  match comp_opt {
    Some(comp) => {
      if comp.window is Some(_) || comp.is_aggregation {
        let local_ss_visited : Map[Int32, Bool] = Map([])
        local_ss_visited.set(cid, true)
        let has_ss = self.expr_has_explicit_sstring_in_stage(
          stage,
          comp.expr,
          local_ss_visited,
        )
        let coll : SqliteCollationProv = if has_ss {
          OpaqueSString
        } else {
          NoCollation
        }
        let res = (KnownNone, coll, false)
        memo.set(cid, res)
        return res
      }
      let prev_cycle = hit_cycle[0]
      hit_cycle[0] = false
      visiting.set(cid, true)
      let res = self.expr_col_provenance_inner(
        stage,
        comp.expr,
        visiting,
        memo,
        ss_visited,
        hit_cycle,
      )
      visiting.remove(cid)
      if !hit_cycle[0] {
        memo.set(cid, res)
      }
      hit_cycle[0] = prev_cycle || hit_cycle[0]
      res
    }
    None =>
      match self.lookup_stage_source_col(stage, cid) {
        Some(info) =>
          (info.affinity_prov, info.collation_prov, info.lost_affinity)
        None => {
          let _ = span
          (Unknown, NoCollation, false)
        }
      }
  }
}

///|
/// Check whether `expr` (recursively expanding in-stage computes, cycle-safely) contains
/// any raw `SString` subexpression. In SQLite, an explicit `COLLATE` clause inside a
/// subexpression (e.g. `COALESCE(x COLLATE NOCASE, 'z')`, `CASE ...`, `lower(x COLLATE NOCASE)`,
/// `MAX(x COLLATE NOCASE)`) propagates `EP_Collate` upward through compound expressions.
fn Planner::expr_has_explicit_sstring_in_stage(
  self : Planner,
  stage : StageState,
  expr : @rq.Expr,
  visited : Map[Int32, Bool],
) -> Bool {
  match expr.kind {
    SString(_) => true
    ColumnRef(inner_cid) => {
      if visited.contains(inner_cid) {
        return false
      }
      let comp_opt : @rq.Compute? = match
        stage.post_agg_computes.get(inner_cid) {
        Some(c) => Some(c)
        None =>
          match stage.agg_computes.get(inner_cid) {
            Some(c) => Some(c)
            None =>
              match stage.window_computes.get(inner_cid) {
                Some(c) => Some(c)
                None => stage.stage_computes.get(inner_cid)
              }
          }
      }
      match comp_opt {
        Some(comp) => {
          visited.set(inner_cid, true)
          self.expr_has_explicit_sstring_in_stage(stage, comp.expr, visited)
        }
        None => false
      }
    }
    Unary(_, inner) | Cast(inner, _) =>
      self.expr_has_explicit_sstring_in_stage(stage, inner, visited)
    Binary(_, l, r) =>
      self.expr_has_explicit_sstring_in_stage(stage, l, visited) ||
      self.expr_has_explicit_sstring_in_stage(stage, r, visited)
    BuiltinCall(_, args) | Array(args) => {
      for a in args {
        if self.expr_has_explicit_sstring_in_stage(stage, a, visited) {
          return true
        }
      }
      false
    }
    Case(branches, otherwise) => {
      for br in branches {
        let (c, v) = br
        if self.expr_has_explicit_sstring_in_stage(stage, c, visited) ||
          self.expr_has_explicit_sstring_in_stage(stage, v, visited) {
          return true
        }
      }
      match otherwise {
        Some(o) => self.expr_has_explicit_sstring_in_stage(stage, o, visited)
        None => false
      }
    }
    FString(parts) => {
      for p in parts {
        match p {
          Expr(e, _) =>
            if self.expr_has_explicit_sstring_in_stage(stage, e, visited) {
              return true
            }
          Literal(_) => ()
        }
      }
      false
    }
    Range(s_opt, e_opt) => {
      let s_has = match s_opt {
        Some(s) => self.expr_has_explicit_sstring_in_stage(stage, s, visited)
        None => false
      }
      let e_has = match e_opt {
        Some(e) => self.expr_has_explicit_sstring_in_stage(stage, e, visited)
        None => false
      }
      s_has || e_has
    }
    Literal(_) | Param(_) => false
  }
}

///|
fn Planner::expr_col_provenance_inner(
  self : Planner,
  stage : StageState,
  expr : @rq.Expr,
  visiting : Map[Int32, Bool],
  memo : Map[Int32, (SqliteAffinityProv, SqliteCollationProv, Bool)],
  ss_visited : Map[Int32, Bool],
  hit_cycle : Array[Bool],
) -> (SqliteAffinityProv, SqliteCollationProv, Bool) {
  match expr.kind {
    ColumnRef(inner_cid) =>
      self.stage_col_provenance_inner(
        stage,
        inner_cid,
        expr.span,
        visiting,
        memo,
        ss_visited,
        hit_cycle,
      )
    Unary(Pos, inner) => {
      let (_, coll, _) = self.expr_col_provenance_inner(
        stage, inner, visiting, memo, ss_visited, hit_cycle,
      )
      // Unary `+` strips affinity (`NONE`) while preserving SQLite collation.
      (KnownNone, coll, false)
    }
    Cast(inner, raw_ty) => {
      let (_, inner_coll, _) = self.expr_col_provenance_inner(
        stage, inner, visiting, memo, ss_visited, hit_cycle,
      )
      // In SQLite, `CAST(col AS type)` preserves `col`'s collation while imposing `type`'s affinity.
      let aff = sqlite_cast_affinity(raw_ty, expr.span)
      let aff_prov : SqliteAffinityProv = if aff == "NONE" {
        KnownNone
      } else {
        KnownCast(aff)
      }
      (aff_prov, inner_coll, false)
    }
    Binary(DivInt, _, _) => {
      // On SQLite, `//` compiles to `CAST(a / b AS INTEGER)` (`INTEGER` affinity).
      let coll : SqliteCollationProv = if self.expr_has_explicit_sstring_in_stage(
          stage, expr, ss_visited,
        ) {
        OpaqueSString
      } else {
        NoCollation
      }
      (KnownCast("INTEGER"), coll, false)
    }
    SString(_) => (Unknown, OpaqueSString, false)
    _ =>
      if self.expr_has_explicit_sstring_in_stage(stage, expr, ss_visited) {
        (KnownNone, OpaqueSString, false)
      } else {
        (KnownNone, NoCollation, false)
      }
  }
}

///|
/// Return `true` when `expr` directly references a SQLite `lost_affinity` column
/// (unwrapped through pass-through `ColumnRef` computes; explicit unary `+` terminates
/// affinity tracking because `+x` already strips comparison affinity in SQLite).
fn Planner::expr_is_lost_affinity_col(
  self : Planner,
  stage : StageState,
  expr : @rq.Expr,
  visited : Map[Int32, Bool],
) -> Bool {
  match expr.kind {
    ColumnRef(cid) => {
      if visited.contains(cid) {
        return false
      }
      let comp_opt : @rq.Compute? = match stage.post_agg_computes.get(cid) {
        Some(c) => Some(c)
        None => stage.stage_computes.get(cid)
      }
      match comp_opt {
        Some(comp) => {
          visited.set(cid, true)
          self.expr_is_lost_affinity_col(stage, comp.expr, visited)
        }
        None =>
          match self.lookup_stage_source_col(stage, cid) {
            Some(info) => info.lost_affinity
            None => false
          }
      }
    }
    _ => false
  }
}

///|
/// Reject SQLite affinity-sensitive comparisons (`==`/`!=`/`<`/`<=`/`>`/`>=`/`std.in`)
/// or opaque `SString` expressions while a column whose affinity was stripped with `+`
/// remains visible in scope.
fn Planner::check_sqlite_lost_affinity_expr(
  self : Planner,
  stage : StageState,
  expr : @rq.Expr,
  span : @syntax.Span,
) -> Result[Unit, SqlError] {
  let mut any_lost = false
  for _, info in stage.source_cols {
    if info.lost_affinity {
      any_lost = true
      break
    }
  }
  if !any_lost {
    return Ok(())
  }
  self.check_sqlite_lost_affinity_expr_inner(stage, expr, span)
}

///|
fn Planner::check_sqlite_lost_affinity_expr_inner(
  self : Planner,
  stage : StageState,
  expr : @rq.Expr,
  span : @syntax.Span,
) -> Result[Unit, SqlError] {
  let reject = fn(sp : @syntax.Span) -> Result[Unit, SqlError] {
    Err(
      SqlError::new(
        UnsupportedFeature,
        "SQLite cannot prove comparison affinity equivalence on a column whose affinity was stripped across compound `append`/`loop` arms",
        sp,
        hint="explicitly cast both branches (e.g. `as int` or `as text`) or use the same source table column in both arms",
      ),
    )
  }
  match expr.kind {
    Binary(op, lhs, rhs) => {
      let is_cmp = match op {
        Eq | Ne | Lt | Lte | Gt | Gte | In => true
        _ => false
      }
      let is_null_cmp = match (lhs.kind, rhs.kind) {
        (Literal(Null), _) | (_, Literal(Null)) => true
        _ => false
      }
      if is_cmp && !is_null_cmp {
        if self.expr_is_lost_affinity_col(stage, lhs, Map([])) ||
          self.expr_is_lost_affinity_col(stage, rhs, Map([])) {
          return reject(expr.span)
        }
        if op == In {
          match rhs.kind {
            Array(items) =>
              for it in items {
                if self.expr_is_lost_affinity_col(stage, it, Map([])) {
                  return reject(expr.span)
                }
              }
            Range(s_opt, e_opt) => {
              match s_opt {
                Some(s) if self.expr_is_lost_affinity_col(stage, s, Map([])) =>
                  return reject(expr.span)
                _ => ()
              }
              match e_opt {
                Some(e) if self.expr_is_lost_affinity_col(stage, e, Map([])) =>
                  return reject(expr.span)
                _ => ()
              }
            }
            _ => ()
          }
        }
      }
      match self.check_sqlite_lost_affinity_expr_inner(stage, lhs, span) {
        Ok(_) => self.check_sqlite_lost_affinity_expr_inner(stage, rhs, span)
        Err(e) => Err(e)
      }
    }
    BuiltinCall(name, args) => {
      if (name == "std.any" || name == "std.every") && !args.is_empty() {
        // On SQLite, `std.any` / `std.every` compile to `MAX(x <> 0)` / `MIN(x <> 0)`,
        // which depend on `x`'s column affinity (e.g. TEXT `'0' <> 0` is FALSE vs `+'0' <> 0` TRUE).
        if self.expr_is_lost_affinity_col(stage, args[0], Map([])) {
          return reject(expr.span)
        }
      }
      if name == "std.in" && !args.is_empty() {
        if self.expr_is_lost_affinity_col(stage, args[0], Map([])) {
          return reject(expr.span)
        }
        if args.length() >= 2 {
          match args[1].kind {
            Array(items) =>
              for it in items {
                if self.expr_is_lost_affinity_col(stage, it, Map([])) {
                  return reject(expr.span)
                }
              }
            Range(s_opt, e_opt) => {
              match s_opt {
                Some(s) if self.expr_is_lost_affinity_col(stage, s, Map([])) =>
                  return reject(expr.span)
                _ => ()
              }
              match e_opt {
                Some(e) if self.expr_is_lost_affinity_col(stage, e, Map([])) =>
                  return reject(expr.span)
                _ => ()
              }
            }
            _ =>
              if self.expr_is_lost_affinity_col(stage, args[1], Map([])) {
                return reject(expr.span)
              }
          }
        }
      }
      for a in args {
        match self.check_sqlite_lost_affinity_expr_inner(stage, a, span) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
      }
      Ok(())
    }
    Unary(_, inner) | Cast(inner, _) =>
      self.check_sqlite_lost_affinity_expr_inner(stage, inner, span)
    Case(branches, otherwise) => {
      for br in branches {
        let (c, v) = br
        match self.check_sqlite_lost_affinity_expr_inner(stage, c, span) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
        match self.check_sqlite_lost_affinity_expr_inner(stage, v, span) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
      }
      match otherwise {
        Some(o) => self.check_sqlite_lost_affinity_expr_inner(stage, o, span)
        None => Ok(())
      }
    }
    SString(_) =>
      // A `lost_affinity` column is visible in the current SQL scope (checked by caller);
      // raw SQL text inside `SString` can reference visible columns directly (e.g. `s"x = '1'"`)
      // as well as via interpolation (`s"{x} = '1'"`), so treat any scalar `SString` as opaque.
      reject(expr.span)
    FString(parts) => {
      for p in parts {
        match p {
          Expr(e, _) =>
            match self.check_sqlite_lost_affinity_expr_inner(stage, e, span) {
              Ok(_) => ()
              Err(e2) => return Err(e2)
            }
          Literal(_) => ()
        }
      }
      Ok(())
    }
    Array(items) => {
      for it in items {
        match self.check_sqlite_lost_affinity_expr_inner(stage, it, span) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
      }
      Ok(())
    }
    Range(s_opt, e_opt) => {
      match s_opt {
        Some(s) =>
          match self.check_sqlite_lost_affinity_expr_inner(stage, s, span) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
        None => ()
      }
      match e_opt {
        Some(e) => self.check_sqlite_lost_affinity_expr_inner(stage, e, span)
        None => Ok(())
      }
    }
    ColumnRef(_) | Literal(_) | Param(_) => Ok(())
  }
}

///|
/// Return `true` when `left_aff` and `right_aff` are provably identical SQLite affinities,
/// allowing bare column projection in a SQLite compound `append` CTE without `+col`.
fn sqlite_affinities_provably_same(
  left_aff : SqliteAffinityProv,
  right_aff : SqliteAffinityProv,
) -> Bool {
  match (left_aff, right_aff) {
    (ExternCol(p1, c1), ExternCol(p2, c2)) => p1 == p2 && c1 == c2
    (KnownCast(a1), KnownCast(a2)) => a1 == a2
    (KnownNone, KnownNone) => true
    _ => false
  }
}

///|
/// Wrap a `SqlSelectItem::Expr` in SQLite unary `+(...)` to suppress compound-view
/// `RealAffinity` coercion while preserving exact runtime storage class and `COLLATE`.
fn wrap_select_item_unary_plus(
  item : SqlSelectItem,
  alias_sql_opt : String?,
) -> SqlSelectItem {
  match item {
    Expr(expr_sql, existing_alias) => {
      let target_alias = match alias_sql_opt {
        Some(_) => alias_sql_opt
        None => existing_alias
      }
      Expr("+(" + expr_sql + ")", target_alias)
    }
    other => other
  }
}
