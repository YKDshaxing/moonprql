///|
/// Result of planning a `Transform::SetOp`.
priv enum SetOpOutcome {
  Done(SqlBody, Array[CtePosCol?], Bool, UnmatSStringKind)
  Continue(StageState)
}

///|
/// Check whether `stage` has any shared window computation across `proj_cids`
/// (rejecting illegal compute cycles with `InvalidIr`).
fn stage_has_shared_window_on(
  stage : StageState,
  dialect : Dialect,
  proj_cids : Array[Int32],
  span : @syntax.Span,
) -> Result[Bool, SqlError] {
  if stage.window_computes.is_empty() {
    return Ok(false)
  }
  let root_weights : Map[Int32, Int32] = Map([])
  for cid in proj_cids {
    root_weights.set(cid, sat_add_pos(root_weights.get(cid).unwrap_or(0), 1))
  }
  let win_uses : Map[Int32, Int32] = Map([])
  if count_stage_window_uses_batch(stage, dialect, root_weights, win_uses) {
    return Err(
      SqlError::new(
        InvalidIr,
        "cyclic compute dependency detected while counting window uses",
        span,
      ),
    )
  }
  for _, cnt in win_uses {
    if cnt >= 2 {
      return Ok(true)
    }
  }
  Ok(false)
}

///|
/// Lookup non-window computes (`post_agg_computes` > `agg_computes` > `stage_computes`).
fn lookup_non_window_stage_compute(
  stage : StageState,
  cid : Int32,
) -> @rq.Compute? {
  match stage.post_agg_computes.get(cid) {
    Some(c) => Some(c)
    None =>
      match stage.agg_computes.get(cid) {
        Some(c) => Some(c)
        None => stage.stage_computes.get(cid)
      }
  }
}

///|
/// Linear O(V + E) dialect-weighted transitive counter for non-window computes
/// (`post_agg_computes`, `agg_computes`, `stage_computes`) over a multi-root batch.
/// Rejects illegal compute dependency cycles with `InvalidIr`.
fn count_stage_compute_uses_batch(
  stage : StageState,
  dialect : Dialect,
  root_weights : Map[Int32, Int32],
  counts : Map[Int32, Int32],
  span : @syntax.Span,
) -> Result[Unit, SqlError] {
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
          match state.get(cid) {
            Some(1) =>
              return Err(
                SqlError::new(
                  InvalidIr,
                  "cyclic compute dependency detected at column id \{cid}",
                  span,
                ),
              )
            Some(2) => continue
            _ => ()
          }
          match lookup_non_window_stage_compute(stage, cid) {
            None => ()
            Some(comp) => {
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
  }
  let acc : Map[Int32, Int32] = Map([])
  for rcid, rw in root_weights {
    if rw > 0 && adj.contains(rcid) {
      acc.set(rcid, sat_add_pos(acc.get(rcid).unwrap_or(0), rw))
    }
  }
  let mut idx = post_order.length() - 1
  while idx >= 0 {
    let cid = post_order[idx]
    idx -= 1
    let w = acc.get(cid).unwrap_or(0)
    if w > 0 {
      counts.set(cid, sat_add_pos(counts.get(cid).unwrap_or(0), w))
      match adj.get(cid) {
        Some(child_counts) =>
          for rcid, mult in child_counts {
            if adj.contains(rcid) {
              let nw = sat_mul_pos(w, mult)
              acc.set(rcid, sat_add_pos(acc.get(rcid).unwrap_or(0), nw))
            }
          }
        None => ()
      }
    }
  }
  Ok(())
}

///|
/// Iterative (O(1) host call stack) check whether `cid` (in `post_agg_computes` /
/// `stage_computes`) transitively references any `cid` in `targets`.
fn stage_compute_depends_on_set(
  stage : StageState,
  cid : Int32,
  targets : Map[Int32, Bool],
  visited : Map[Int32, Bool],
) -> Bool {
  let stack : Array[Int32] = [cid]
  while !stack.is_empty() {
    match stack.pop() {
      None => break
      Some(cur) => {
        if targets.contains(cur) {
          return true
        }
        if visited.contains(cur) {
          continue
        }
        let comp_opt : @rq.Compute? = match stage.post_agg_computes.get(cur) {
          Some(c) => Some(c)
          None => stage.stage_computes.get(cur)
        }
        if comp_opt is Some(comp) {
          visited.set(cur, true)
          let refs : Array[Int32] = []
          let rseen : Map[Int32, Bool] = Map([])
          collect_expr_cids(comp.expr, refs, rseen)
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
/// Split a closed left-hand `SetOp` stage into a preliminary CTE whenever `left_cids`
/// evaluates any `window_compute` or `SString`-containing compute `>= 2` weighted times,
/// deferring outer wrapper computes to a fresh stage so every window and volatile UDF
/// evaluates at most once.
fn Planner::prepare_closed_left_setop_stage(
  self : Planner,
  stage : StageState,
  left_cids : Array[Int32],
  sspan : @syntax.Span,
) -> Result[StageState, SqlError] {
  let mut cur = stage
  // 1. Split shared window computations (matching `compute_closed_cte_window_split`).
  let has_shared_win = match
    stage_has_shared_window_on(cur, self.dialect, left_cids, sspan) {
    Ok(v) => v
    Err(e) => return Err(e)
  }
  if has_shared_win {
    let (base_cids, next_deferred) = compute_closed_cte_window_split(
      cur,
      self.dialect,
      left_cids,
    )
    let (base_sel, base_pcols, _) = match
      self.render_stage_select(
        cur,
        base_cids,
        cur.has_take,
        true,
        false,
        true,
        None,
        sspan,
      ) {
      Ok(t) => t
      Err(e) => return Err(e)
    }
    let cte_name = match self.alloc_cte_name(sspan) {
      Ok(n) => n
      Err(e) => return Err(e)
    }
    let q_cte = match self.quote_ident(cte_name, sspan) {
      Ok(q) => q
      Err(e) => return Err(e)
    }
    let was_mat = self.cte_needs_sqlite_materialized(cur, base_cids, sspan)
    match self.push_cte(cte_name, Select(base_sel), was_mat, sspan) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
    let next_src : Map[Int32, SourceColInfo] = Map([])
    for idx in 0..<base_cids.length() {
      match base_pcols[idx] {
        Some(pcol) =>
          next_src.set(base_cids[idx], {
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
              "missing physical CTE column name for left set-op shared window cid \{base_cids[idx]}",
              sspan,
            ),
          )
      }
    }
    cur = StageState::new_from_cte(
      cte_name,
      q_cte,
      next_src,
      Map([]),
      Map([]),
      Map([]),
      Map([]),
      next_deferred,
      [],
      inlined_setop_trefs=cur.inlined_setop_trefs,
      unmat_sstring_source=classify_stage_cte_unmat_sstring(
        cur, base_cids, was_mat, sspan,
      ),
    )
  }
  // 2. Split shared `SString` computes (weighted across `stage_computes`, `agg_computes`, `post_agg_computes`).
  if !cur.stage_computes.is_empty() ||
    !cur.agg_computes.is_empty() ||
    !cur.post_agg_computes.is_empty() {
    let counts : Map[Int32, Int32] = Map([])
    let root_weights : Map[Int32, Int32] = Map([])
    for cid in left_cids {
      root_weights.set(cid, sat_add_pos(root_weights.get(cid).unwrap_or(0), 1))
    }
    match
      count_stage_compute_uses_batch(
        cur,
        self.dialect,
        root_weights,
        counts,
        sspan,
      ) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
    let reused_ss : Map[Int32, Bool] = Map([])
    for cid, cnt in counts {
      if cnt >= 2 &&
        stage_expr_contains_any_sstring(
          cur,
          { kind: ColumnRef(cid), span: sspan, },
          Map([]),
        ) {
        reused_ss.set(cid, true)
      }
    }
    if !reused_ss.is_empty() {
      let base_cids : Array[Int32] = []
      let proj_seen : Map[Int32, Bool] = Map([])
      let next_deferred : Map[Int32, @rq.Compute] = Map([])
      let defer_visited : Map[Int32, Bool] = Map([])
      let worklist : Array[Int32] = []
      for cid in left_cids {
        worklist.push(cid)
      }
      let mut cursor : Int32 = 0
      while cursor < worklist.length() {
        let cid = worklist[cursor]
        cursor += 1
        let wrapper_opt : @rq.Compute? = if reused_ss.contains(cid) ||
          cur.agg_computes.contains(cid) {
          None
        } else {
          match cur.post_agg_computes.get(cid) {
            Some(c) => Some(c)
            None => cur.stage_computes.get(cid)
          }
        }
        match wrapper_opt {
          Some(comp) if stage_compute_depends_on_set(
              cur,
              cid,
              reused_ss,
              Map([]),
            ) =>
            if !defer_visited.contains(cid) {
              defer_visited.set(cid, true)
              next_deferred.set(cid, comp)
              let refs : Array[Int32] = []
              let rseen : Map[Int32, Bool] = Map([])
              collect_expr_cids(comp.expr, refs, rseen)
              for rcid in refs {
                worklist.push(rcid)
              }
            }
          _ =>
            if !proj_seen.contains(cid) {
              proj_seen.set(cid, true)
              base_cids.push(cid)
            }
        }
      }
      let (base_sel, base_pcols, _) = match
        self.render_stage_select(
          cur,
          base_cids,
          cur.has_take,
          true,
          false,
          true,
          None,
          sspan,
        ) {
        Ok(t) => t
        Err(e) => return Err(e)
      }
      let cte_name = match self.alloc_cte_name(sspan) {
        Ok(n) => n
        Err(e) => return Err(e)
      }
      let q_cte = match self.quote_ident(cte_name, sspan) {
        Ok(q) => q
        Err(e) => return Err(e)
      }
      let was_mat = self.dialect == Sqlite
      match self.push_cte(cte_name, Select(base_sel), was_mat, sspan) {
        Ok(_) => ()
        Err(e) => return Err(e)
      }
      let next_src : Map[Int32, SourceColInfo] = Map([])
      for idx in 0..<base_cids.length() {
        match base_pcols[idx] {
          Some(pcol) =>
            next_src.set(base_cids[idx], {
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
                "missing physical CTE column name for left set-op shared s-string cid \{base_cids[idx]}",
                sspan,
              ),
            )
        }
      }
      cur = StageState::new_from_cte(
        cte_name,
        q_cte,
        next_src,
        Map([]),
        Map([]),
        Map([]),
        Map([]),
        next_deferred,
        [],
        inlined_setop_trefs=cur.inlined_setop_trefs,
        unmat_sstring_source=classify_stage_cte_unmat_sstring(
          cur, base_cids, was_mat, sspan,
        ),
      )
    }
  }
  Ok(cur)
}

///|
/// Return `true` when `expr` resolves through any inlined `ColumnRef` chain directly
/// to a bare `Source` column (no arithmetic, function, or window wrapper).
fn is_bare_source_col_ref(
  expr : @rq.Expr,
  bindings : Map[Int32, ColBinding],
  visiting : Array[Int32],
) -> Bool {
  let visited : Map[Int32, Bool] = Map([])
  for v in visiting {
    visited.set(v, true)
  }
  let mut cur = expr
  while true {
    match cur.kind {
      ColumnRef(cid) =>
        if visited.contains(cid) {
          return false
        } else {
          visited.set(cid, true)
          match bindings.get(cid) {
            Some(Source(_, _)) => return true
            Some(Inline(inlined)) => cur = inlined
            Some(InlineWindow(_)) | None => return false
          }
        }
      _ => return false
    }
  }
  false
}

///|
/// Collect all reserved lowercased column names across `self.query.columns` to guard
/// synthesized internal CTE column names (`_expr_N`) against collisions.
fn Planner::collect_reserved_internal_names(
  self : Planner,
) -> Map[String, Bool] {
  let reserved : Map[String, Bool] = Map([])
  for col_meta in self.query.columns {
    match col_meta.name {
      Some(n) if !n.is_empty() => reserved.set(ascii_to_lower(n), true)
      _ => ()
    }
    match col_meta.origin {
      TableColumn(_, _, cname) if !cname.is_empty() =>
        reserved.set(ascii_to_lower(cname), true)
      _ => ()
    }
  }
  reserved
}

///|
/// If lowercase `name` is a SQLite auto-renamed duplicate of an open-CTE helper
/// (`_mp_expr_<digits>:<suffix>` whose suffix starts with a digit), return the
/// helper family root `_mp_expr_<digits>`. Exact helper roots are reserved
/// separately by `collect_reserved_internal_names`.
fn sqlite_open_helper_family_root(name : String) -> String? {
  if !name.has_prefix("_mp_expr_") {
    return None
  }
  let chars : Array[Char] = []
  for ch in name {
    chars.push(ch)
  }
  let mut i : Int32 = 9
  let mut digits = 0
  while i < chars.length() && is_ascii_digit(chars[i]) {
    digits += 1
    i += 1
  }
  if digits == 0 || i >= chars.length() || chars[i] != ':' {
    return None
  }
  let root_end = i
  i += 1
  if i >= chars.length() || !is_ascii_digit(chars[i]) {
    return None
  }
  let sb = StringBuilder()
  for j in 0..<root_end {
    sb.write_char(chars[j])
  }
  Some(sb.to_string())
}

///|
/// SQLite renames duplicate `SELECT` result names by appending `:N`. When an
/// open-wildcard CTE projects a fresh `_mp_expr_k` before `*`, an input relation
/// exposing both a historical `_mp_expr_k` and `_mp_expr_k:N` gets both renamed,
/// so an explicit reference to `_mp_expr_k:N` silently binds another column.
/// Reserve the whole `_mp_expr_<digits>` family root for every referenced
/// suffixed name so the allocator skips that root; collect roots first to avoid
/// mutating `reserved` while iterating it.
fn reserve_sqlite_open_helper_family_roots(
  reserved : Map[String, Bool],
) -> Unit {
  let roots : Array[String] = []
  for name, flagged in reserved {
    if flagged {
      match sqlite_open_helper_family_root(name) {
        Some(root) => if !reserved.contains(root) { roots.push(root) }
        None => ()
      }
    }
  }
  for root in roots {
    reserved.set(root, true)
  }
}

///|
/// Map a closed `right_cids` list from `mapping` onto `mat_r`'s positional CTE columns
/// via `bottom_tref.columns` (supporting arbitrary positional alignment or hand-crafted RQ order).
fn map_closed_right_cids_to_pos_cols(
  bottom_tref : @rq.TableRef,
  mat_r : MaterializedTable,
  right_cids : Array[Int32],
  span : @syntax.Span,
) -> Result[Array[CtePosCol], SqlError] {
  let by_cid : Map[Int32, CtePosCol] = Map([])
  let pos_count = mat_r.pos_cols.length()
  for i in 0..<bottom_tref.columns.length() {
    if i < pos_count {
      let (_, cid) = bottom_tref.columns[i]
      match mat_r.pos_cols[i] {
        Some(pcol) => by_cid.set(cid, pcol)
        None => ()
      }
    }
  }
  let out : Array[CtePosCol] = []
  for rcid in right_cids {
    match by_cid.get(rcid) {
      Some(pcol) => out.push(pcol)
      None =>
        return Err(
          SqlError::new(
            InvalidIr,
            "right-hand set operation column cid \{rcid} is missing from materialized table",
            span,
          ),
        )
    }
  }
  Ok(out)
}

///|
/// Check whether `right_cids` matches `bottom_tref.columns[0..<k]` in exact 1-to-1 order.
fn right_cids_match_tref_identity(
  bottom_tref : @rq.TableRef,
  right_cids : Array[Int32],
) -> Bool {
  if bottom_tref.columns.length() < right_cids.length() {
    return false
  }
  for i in 0..<right_cids.length() {
    let (_, tref_cid) = bottom_tref.columns[i]
    if tref_cid != right_cids[i] {
      return false
    }
  }
  true
}

///|
/// Plan a `Transform::SetOp(kind, bottom_tref, mapping, sspan)` for `Generic` and `Sqlite`.
fn Planner::apply_setop_transform(
  self : Planner,
  stage : StageState,
  kind : @rq.SetOpKind,
  bottom_tref : @rq.TableRef,
  mapping : Array[(Int32, Int32, Int32)],
  explicit_left_shape : Array[Int32]?,
  transforms : Array[@rq.Transform],
  setop_idx : Int32,
  last_idx : Int32,
  is_cte : Bool,
  sspan : @syntax.Span,
) -> Result[SetOpOutcome, SqlError] {
  let op_name = kind.as_str()
  let bottom_decl = match self.require_table_decl(bottom_tref.source, sspan) {
    Ok(d) => d
    Err(e) => return Err(e)
  }
  if bottom_decl.relation.kind is Loop(_, _, _) {
    for pair in bottom_tref.columns {
      let (_, cid) = pair
      match self.validate_setop_origin_acyclic(cid, sspan) {
        Ok(_) => ()
        Err(e) => return Err(e)
      }
    }
  }
  // 1. Validate left shape strictly from `explicit_left_shape` (emitted by resolver when `!top_closed`)
  //    or `mapping`'s `l_cid`s, and right shape strictly from `bottom_decl.relation.columns`
  //    (ignoring on-demand materialized columns appended to `bottom_tref.columns`).
  let left_cids : Array[Int32] = []
  let right_cids : Array[Int32] = []
  let out_cids : Array[Int32] = []
  for triple in mapping {
    let (out_cid, l_cid, r_cid) = triple
    out_cids.push(out_cid)
    left_cids.push(l_cid)
    right_cids.push(r_cid)
  }
  let mut left_wc_count : Int32 = 0
  let mut left_single_count : Int32 = 0
  match explicit_left_shape {
    Some(pre_cids) => {
      for cid in pre_cids {
        if self.is_wildcard_cid(cid) {
          left_wc_count += 1
        } else {
          left_single_count += 1
        }
      }
      if left_wc_count == 0 && left_single_count != mapping.length() {
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "set operation `\{op_name}` left projection count (\{left_single_count}) does not match set-op mapping (\{mapping.length()})",
            sspan,
          ),
        )
      }
    }
    None =>
      for cid in left_cids {
        if self.is_wildcard_cid(cid) {
          left_wc_count += 1
        } else {
          left_single_count += 1
        }
      }
  }
  let left_is_closed = left_wc_count == 0 && left_single_count >= 1
  let left_is_pure_wc = left_wc_count == 1 && left_single_count == 0
  if self.dialect == Glaredb && (kind == Remove || kind == Intersect) {
    return Err(
      SqlError::new(
        UnsupportedFeature,
        "`sql.glaredb` does not support multiset `\{op_name}` yet",
        sspan,
        hint="use a dialect with verified multiset support such as `sql.postgres`, `sql.duckdb`, or `sql.sqlite`",
      ),
    )
  }
  let mut right_wc_count : Int32 = 0
  let mut right_single_count : Int32 = 0
  for rel_col in bottom_decl.relation.columns {
    match rel_col {
      Wildcard => right_wc_count += 1
      Single(_) => right_single_count += 1
    }
  }
  let right_is_closed = right_wc_count == 0 && right_single_count >= 1
  let right_is_pure_wc = right_wc_count == 1 && right_single_count == 0
  if left_is_closed && right_is_closed {
    if right_single_count != mapping.length() {
      return Err(
        SqlError::new(
          UnsupportedFeature,
          "set operation `\{op_name}` requires matching column counts on both sides",
          sspan,
        ),
      )
    }
    for i in 0..<mapping.length() {
      if self.is_wildcard_cid(left_cids[i]) ||
        self.is_wildcard_cid(right_cids[i]) {
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "set operation `\{op_name}` requires closed schemas on both sides without wildcards",
            sspan,
            hint="close both inputs with an explicit `select { ... }`",
          ),
        )
      }
    }
  } else if left_is_pure_wc && right_is_pure_wc {
    if mapping.length() != 1 ||
      !self.is_wildcard_cid(left_cids[0]) ||
      !self.is_wildcard_cid(right_cids[0]) {
      return Err(
        SqlError::new(
          UnsupportedFeature,
          "open-wildcard `\{op_name}` requires plain single-table wildcards on both sides without extra derived columns",
          sspan,
          hint="close both inputs with an explicit `select { ... }`",
        ),
      )
    }
    let left_wc_has_extra = match
      self.resolve_wildcard_tref_id(stage, left_cids[0]) {
      Some(tid) => stage.wildcard_has_extra_cols.contains(tid)
      None => false
    }
    if left_wc_has_extra {
      return Err(
        SqlError::new(
          UnsupportedFeature,
          "open-wildcard `\{op_name}` cannot combine a branch whose CTE projects extra hidden columns alongside `*`",
          sspan,
          hint="close both inputs with an explicit `select { ... }`",
        ),
      )
    }
    if (
        self.dialect == Sqlite ||
        self.dialect == Clickhouse ||
        self.dialect == Bigquery ||
        self.dialect == Mssql ||
        self.dialect == Snowflake ||
        self.dialect == Oracle ||
        self.dialect == Redshift
      ) &&
      (kind == Remove || kind == Intersect) {
      let msg = if self.dialect == Sqlite {
        "SQLite does not support multiset `\{op_name}` on open-wildcard relations"
      } else {
        "`\{self.dialect.as_str()}` does not support multiset `\{op_name}` on open-wildcard relations"
      }
      return Err(
        SqlError::new(
          UnsupportedFeature,
          msg,
          sspan,
          hint="close both inputs with an explicit `select { ... }` so multiset semantics can be preserved",
        ),
      )
    }
    if self.dialect == Duckdb &&
      kind == Intersect &&
      self.policy.intersect_mode == Upstream {
      return Err(
        SqlError::new(
          UnsupportedFeature,
          "`sql.duckdb` does not support `intersect` on open-wildcard relations under `IntersectMode::Upstream`",
          sspan,
          hint="close both inputs with an explicit `select { ... }`, or enable `IntersectMode::BagAll`",
        ),
      )
    }
  } else {
    return Err(
      SqlError::new(
        UnsupportedFeature,
        "set operation `\{op_name}` requires both inputs to be either closed schemas (`select { ... }`) or plain single-table wildcards without extra derived columns",
        sspan,
        hint="close both inputs with an explicit `select { ... }`",
      ),
    )
  }
  let is_open_wildcard = left_is_pure_wc
  // Reject right-hand branch with unconsumed trailing `sort` without `take` (consistent with `join`).
  if self.table_decl_has_trailing_untaken_sort(bottom_decl) {
    return Err(
      SqlError::new(
        UnsupportedFeature,
        "right-hand table of `\{op_name}` has an unconsumed trailing `sort` without `take`",
        sspan,
        hint="pair `sort` with `take` inside the branch or apply `sort` after `\{op_name}`",
      ),
    )
  }
  // 2. Under `IntersectMode::Upstream` (default), `sql.sqlite`, `sql.duckdb`, and `sql.mssql`
  //    follow `prqlc 0.13.14` positional equi-`INNER JOIN` lowering for closed `intersect`
  //    (plain `=`, left-only projection, no DISTINCT). Under `IntersectMode::BagAll`,
  //    fall through to exact multiset `INTERSECT ALL` / window-count lowering.
  if kind == Intersect &&
    self.policy.intersect_mode == Upstream &&
    (self.dialect == Sqlite || self.dialect == Duckdb || self.dialect == Mssql) {
    return self.apply_upstream_join_intersect(
      stage, bottom_tref, bottom_decl, out_cids, left_cids, right_cids, transforms,
      setop_idx, last_idx, is_cte, sspan,
    )
  }
  // 3. Route SQLite closed `remove` / `BagAll intersect` to the unified tagged-stream + `_lid` join-back lowering,
  //    and ClickHouse / BigQuery / MSSQL / Snowflake / Oracle / Redshift to the 2-CTE no-`_lid` window-count lowering.
  if self.dialect == Sqlite && (kind == Remove || kind == Intersect) {
    return self.apply_sqlite_multiset_setop(
      stage, kind, bottom_tref, bottom_decl, out_cids, left_cids, right_cids, transforms,
      setop_idx, last_idx, is_cte, sspan,
    )
  }
  if (
      self.dialect == Clickhouse ||
      self.dialect == Bigquery ||
      self.dialect == Mssql ||
      self.dialect == Snowflake ||
      self.dialect == Oracle ||
      self.dialect == Redshift
    ) &&
    (kind == Remove || kind == Intersect) {
    return self.apply_window_multiset_setop(
      stage, kind, bottom_tref, bottom_decl, out_cids, left_cids, right_cids, transforms,
      setop_idx, last_idx, is_cte, sspan,
    )
  }
  // 4. Plan `Append` (all dialects) and `Remove`/`Intersect` (Generic/Postgres/Mysql/Duckdb/Ansi) via compound SQL.
  self.apply_compound_setop(
    stage, kind, bottom_tref, bottom_decl, out_cids, left_cids, right_cids, is_open_wildcard,
    transforms, setop_idx, last_idx, is_cte, sspan,
  )
}

///|
/// Upstream `prqlc 0.13.14` positional equi-`INNER JOIN` lowering for closed `std.intersect`
/// on `Sqlite`, `Duckdb`, and `Mssql` (`IntersectMode::Upstream`):
/// - Matches columns strictly by position in `mapping` (`left[i] = right[i]`), never by name.
/// - Uses plain SQL `=` (multiplicity `left * right`, NULL != NULL, no `DISTINCT`).
/// - Projects only left columns preserving left output names, order, and SQLite provenance.
/// - Preserves preceding `take`/global-agg/volatile `SString` barriers and CTE budget limits.
fn Planner::apply_upstream_join_intersect(
  self : Planner,
  stage : StageState,
  bottom_tref : @rq.TableRef,
  bottom_decl : @rq.TableDecl,
  out_cids : Array[Int32],
  left_cids : Array[Int32],
  right_cids : Array[Int32],
  transforms : Array[@rq.Transform],
  setop_idx : Int32,
  last_idx : Int32,
  is_cte : Bool,
  sspan : @syntax.Span,
) -> Result[SetOpOutcome, SqlError] {
  let k = out_cids.length()
  let reserved = self.collect_reserved_internal_names()
  // 1. Materialize right branch first and map positional `right_cids` -> physical columns.
  let mat_r = match self.materialize_table_decl(bottom_decl, false, sspan) {
    Ok(m) => m
    Err(e) => return Err(e)
  }
  let r_pcols = match
    map_closed_right_cids_to_pos_cols(bottom_tref, mat_r, right_cids, sspan) {
    Ok(cols) => cols
    Err(e) => return Err(e)
  }
  let left_provs : Array[(SqliteAffinityProv, SqliteCollationProv, Bool)] = []
  for idx in 0..<k {
    left_provs.push(self.stage_col_provenance(stage, left_cids[idx], sspan))
  }
  // 2. Prepare and materialize left branch into its own CTE so preceding `LIMIT`/windows/
  //    self-joins/duplicate aliases never collide with the right branch.
  let stage = match
    self.prepare_closed_left_setop_stage(stage, left_cids, sspan) {
    Ok(s) => s
    Err(e) => return Err(e)
  }
  let (l_sel, l_pcols, _) = match
    self.render_stage_select(
      stage,
      left_cids,
      stage.has_take,
      true,
      false,
      true,
      None,
      sspan,
    ) {
    Ok(t) => t
    Err(e) => return Err(e)
  }
  let l_cte_name = match self.alloc_cte_name(sspan) {
    Ok(n) => n
    Err(e) => return Err(e)
  }
  let q_l_cte = match self.quote_ident(l_cte_name, sspan) {
    Ok(q) => q
    Err(e) => return Err(e)
  }
  let l_mat = self.dialect == Sqlite &&
    self.cte_needs_sqlite_materialized(stage, left_cids, sspan)
  match self.push_cte(l_cte_name, Select(l_sel), l_mat, sspan) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let l_phys_names : Array[String] = []
  let l_q_names : Array[String] = []
  for idx in 0..<k {
    match l_pcols[idx] {
      Some(pcol) => {
        l_phys_names.push(pcol.phys_name)
        let qn = match self.quote_ident(pcol.phys_name, sspan) {
          Ok(q) => q
          Err(e) => return Err(e)
        }
        l_q_names.push(qn)
      }
      None =>
        return Err(
          SqlError::new(
            InvalidIr,
            "missing physical CTE column name for left `intersect` column \{idx}",
            sspan,
          ),
        )
    }
  }
  // 3. On SQLite, pin a branch-local `AS MATERIALIZED` barrier for an unmaterialized right
  //    `SString` source so nested-loop `INNER JOIN` never re-evaluates volatile expressions.
  let mut r_cte_name = mat_r.cte_name
  let r_q_names : Array[String] = []
  if self.dialect == Sqlite && mat_r.unmat_sstring != NoUnmatSString {
    let r_used : Map[String, Bool] = Map([])
    let r_proj_items : Array[SqlSelectItem] = []
    for idx in 0..<k {
      let src_phys = r_pcols[idx].phys_name
      let q_src = match self.quote_ident(src_phys, sspan) {
        Ok(q) => q
        Err(e) => return Err(e)
      }
      let out_phys = if !r_used.contains(ascii_to_lower(src_phys)) {
        r_used.set(ascii_to_lower(src_phys), true)
        src_phys
      } else {
        self.alloc_internal_col_name(r_used, reserved)
      }
      let q_out = match self.quote_ident(out_phys, sspan) {
        Ok(q) => q
        Err(e) => return Err(e)
      }
      if out_phys == src_phys {
        r_proj_items.push(Expr(q_src, None))
      } else {
        r_proj_items.push(Expr(q_src, Some(q_out)))
      }
      r_q_names.push(q_out)
    }
    let q_mat_r = match self.quote_ident(mat_r.cte_name, sspan) {
      Ok(q) => q
      Err(e) => return Err(e)
    }
    let r_mat_cte = match self.alloc_cte_name(sspan) {
      Ok(n) => n
      Err(e) => return Err(e)
    }
    match
      self.push_cte(
        r_mat_cte,
        Select({
          distinct_on: [],
          items: r_proj_items,
          from: Some(q_mat_r),
          joins: [],
          wheres: [],
          group_by: [],
          havings: [],
          qualifies: [],
          order_by: [],
          pagination: NoPagination,
        }),
        true,
        sspan,
      ) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
    r_cte_name = r_mat_cte
  } else {
    for idx in 0..<k {
      let qn = match self.quote_ident(r_pcols[idx].phys_name, sspan) {
        Ok(q) => q
        Err(e) => return Err(e)
      }
      r_q_names.push(qn)
    }
  }
  let q_r_cte = match self.quote_ident(r_cte_name, sspan) {
    Ok(q) => q
    Err(e) => return Err(e)
  }
  // 4. Build positional `ON l.c_i = r.c_i` equi-join predicate (plain `=`, no NULL matching).
  let on_sb = StringBuilder()
  for idx in 0..<k {
    if idx > 0 {
      on_sb.write_string(" AND ")
    }
    on_sb.write_string(q_l_cte)
    on_sb.write_char('.')
    on_sb.write_string(l_q_names[idx])
    on_sb.write_string(" = ")
    on_sb.write_string(q_r_cte)
    on_sb.write_char('.')
    on_sb.write_string(r_q_names[idx])
  }
  let is_terminal_identity = if setop_idx + 1 == last_idx {
    match transforms[last_idx] {
      Select(final_cids) => final_cids == out_cids
      _ => false
    }
  } else {
    false
  }
  let emit_as_cte = !is_terminal_identity || is_cte
  let out_items : Array[SqlSelectItem] = []
  let out_pos_cols : Array[CtePosCol?] = []
  let used_out_names : Map[String, Bool] = Map([])
  for idx in 0..<k {
    let out_meta = match self.require_column_meta(out_cids[idx], sspan) {
      Ok(m) => m
      Err(e) => return Err(e)
    }
    let (l_aff, l_coll, l_lost) = left_provs[idx]
    let expr_sql = q_l_cte + "." + l_q_names[idx]
    if emit_as_cte {
      let desired = match out_meta.name {
        Some(n) if !n.is_empty() && !used_out_names.contains(ascii_to_lower(n)) => {
          used_out_names.set(ascii_to_lower(n), true)
          n
        }
        _ => self.alloc_internal_col_name(used_out_names, reserved)
      }
      let q_out = match self.quote_ident(desired, out_meta.span) {
        Ok(q) => q
        Err(e) => return Err(e)
      }
      if desired == l_phys_names[idx] {
        out_items.push(Expr(expr_sql, None))
      } else {
        out_items.push(Expr(expr_sql, Some(q_out)))
      }
      out_pos_cols.push(
        Some({
          phys_name: desired,
          projected_with_wildcard_same_name: false,
          lost_affinity: l_lost,
          affinity_prov: l_aff,
          collation_prov: l_coll,
        }),
      )
    } else {
      match out_meta.name {
        Some(n) if !n.is_empty() => {
          let q_out = match self.quote_ident(n, out_meta.span) {
            Ok(q) => q
            Err(e) => return Err(e)
          }
          if n == l_phys_names[idx] {
            out_items.push(Expr(expr_sql, None))
          } else {
            out_items.push(Expr(expr_sql, Some(q_out)))
          }
        }
        _ => out_items.push(Expr(expr_sql, None))
      }
      out_pos_cols.push(None)
    }
  }
  let join_sel : SqlSelect = {
    distinct_on: [],
    items: out_items,
    from: Some(q_l_cte),
    joins: [
      {
        side: Inner,
        is_cross: false,
        table_sql: q_r_cte,
        on_sql: on_sb.to_string(),
      },
    ],
    wheres: [],
    group_by: [],
    havings: [],
    qualifies: [],
    order_by: [],
    pagination: NoPagination,
  }
  if is_terminal_identity {
    return Ok(Done(Select(join_sel), out_pos_cols, false, NoUnmatSString))
  }
  let res_cte = match self.alloc_cte_name(sspan) {
    Ok(n) => n
    Err(e) => return Err(e)
  }
  let q_res = match self.quote_ident(res_cte, sspan) {
    Ok(q) => q
    Err(e) => return Err(e)
  }
  match self.push_cte(res_cte, Select(join_sel), false, sspan) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let next_src : Map[Int32, SourceColInfo] = Map([])
  for idx in 0..<k {
    match out_pos_cols[idx] {
      Some(pcol) =>
        next_src.set(out_cids[idx], {
          phys_name: pcol.phys_name,
          table_qualifier: q_res,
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
    Continue(
      StageState::new_from_cte(
        res_cte,
        q_res,
        next_src,
        Map([]),
        Map([]),
        Map([]),
        Map([]),
        Map([]),
        [],
        inlined_setop_trefs=stage.inlined_setop_trefs,
      ),
    ),
  )
}

///|
/// Check whether the trailing suffix `transforms[(setop_idx + 1)..=last_idx]` can attach
/// directly to a top-level (or `is_cte` identity) `SqlBody::Compound` without an outer wrapper CTE.
/// Returns `Some((order_items, limit_sql))` when direct emission is valid.
fn Planner::try_fold_compound_suffix(
  self : Planner,
  stage : StageState,
  out_cids : Array[Int32],
  is_open_wildcard : Bool,
  transforms : Array[@rq.Transform],
  setop_idx : Int32,
  last_idx : Int32,
  is_cte : Bool,
  sspan : @syntax.Span,
) -> Result[(Array[SqlOrderItem], SqlPagination)?, SqlError] {
  guard transforms[last_idx] is Select(final_cids) else { return Ok(None) }
  if final_cids != out_cids {
    return Ok(None)
  }
  if setop_idx + 1 == last_idx {
    return Ok(Some(([], NoPagination)))
  }
  // CTE compound bodies cannot carry trailing `ORDER BY` without `LIMIT`, and
  // any trailing `Sort`/`Take` inside a CTE is handled cleanly by wrapping.
  if is_cte {
    return Ok(None)
  }
  let mut active_sorts : Array[@rq.ColumnSort] = []
  let mut active_take : LimitClause? = None
  let mut saw_take = false
  for j in (setop_idx + 1)..<last_idx {
    match transforms[j] {
      Sort(sorts) => {
        if saw_take {
          return Ok(None)
        }
        active_sorts = sorts
      }
      Take(take) => {
        if !take.partition.is_empty() || saw_take {
          return Ok(None)
        }
        let clause = match eval_take_clause(take, self.dialect, sspan) {
          Ok(c) => c
          Err(e) => return Err(e)
        }
        if !take.sort.is_empty() && active_sorts.is_empty() {
          active_sorts = take.sort
        }
        match clause {
          NoOp => ()
          _ => {
            active_take = Some(clause)
            saw_take = true
          }
        }
      }
      _ => return Ok(None)
    }
  }
  // Verify every `ORDER BY` key is directly resolvable as an unambiguous compound output column.
  let order_items : Array[SqlOrderItem] = []
  if !active_sorts.is_empty() {
    if is_open_wildcard {
      let out_wc = out_cids[0]
      for cs in active_sorts {
        match self.query.column_meta(cs.column) {
          Some(meta) =>
            match (meta.origin, meta.name) {
              (SetOp(_, _, _) | TableColumn(_, _, _), Some(cname)) if !cname.is_empty() &&
                self.cid_matches_setop_wildcard(stage, cs.column, out_wc) => {
                let qn = match self.quote_ident(cname, meta.span) {
                  Ok(q) => q
                  Err(e) => return Err(e)
                }
                order_items.push({ sql: qn, direction: cs.direction, })
              }
              _ => return Ok(None)
            }
          None => return Ok(None)
        }
      }
    } else {
      // Closed compound query: map each `out_cid` to its output name and reject duplicate/anonymous sort keys.
      let name_counts : Map[String, Int32] = Map([])
      let cid_to_name : Map[Int32, String] = Map([])
      for cid in out_cids {
        match self.query.column_meta(cid) {
          Some(meta) =>
            match meta.name {
              Some(n) if !n.is_empty() => {
                let key = ascii_to_lower(n)
                let prev = match name_counts.get(key) {
                  Some(v) => v
                  None => 0
                }
                name_counts.set(key, prev + 1)
                cid_to_name.set(cid, n)
              }
              _ => ()
            }
          None => ()
        }
      }
      for cs in active_sorts {
        match cid_to_name.get(cs.column) {
          Some(n) =>
            match name_counts.get(ascii_to_lower(n)) {
              Some(cnt) if cnt == 1 => {
                let qn = match self.quote_ident(n, sspan) {
                  Ok(q) => q
                  Err(e) => return Err(e)
                }
                order_items.push({ sql: qn, direction: cs.direction, })
              }
              _ => return Ok(None)
            }
          None => return Ok(None)
        }
      }
    }
  }
  let pagination : SqlPagination = match active_take {
    Some(clause) => plan_pagination(clause, self.dialect)
    None => NoPagination
  }
  // MSSQL `TOP (N)` binds to the first `SELECT` arm of a compound `UNION ALL`, and
  // unsorted `OFFSET ... FETCH` needs a synthetic `ORDER BY (SELECT NULL)` which SQL Server
  // rejects on compound set queries (Error 104); wrap in a CTE in both cases.
  if pagination is Top(_) ||
    (
      self.dialect == Mssql &&
      pagination is OffsetFetch(_, _, _) &&
      order_items.is_empty()
    ) {
    return Ok(None)
  }
  Ok(Some((order_items, pagination)))
}

///|
/// Plan a compound set operation (`Append` on Generic/SQLite; `Remove`/`Intersect` on Generic).
fn Planner::apply_compound_setop(
  self : Planner,
  stage : StageState,
  kind : @rq.SetOpKind,
  bottom_tref : @rq.TableRef,
  bottom_decl : @rq.TableDecl,
  out_cids : Array[Int32],
  left_cids : Array[Int32],
  right_cids : Array[Int32],
  is_open_wildcard : Bool,
  transforms : Array[@rq.Transform],
  setop_idx : Int32,
  last_idx : Int32,
  is_cte : Bool,
  sspan : @syntax.Span,
) -> Result[SetOpOutcome, SqlError] {
  let sql_op : SqlSetOp = match kind {
    Append => UnionAll
    Remove => ExceptAll
    Intersect => IntersectAll
  }
  let folded = match
    self.try_fold_compound_suffix(
      stage, out_cids, is_open_wildcard, transforms, setop_idx, last_idx, is_cte,
      sspan,
    ) {
    Ok(f) => f
    Err(e) => return Err(e)
  }
  let will_wrap_in_cte = folded is None || is_cte
  if self.dialect == Sqlite && is_open_wildcard && will_wrap_in_cte {
    return Err(
      SqlError::new(
        UnsupportedFeature,
        "SQLite cannot wrap an open-wildcard `append` in a CTE without risking compound column affinity coercion",
        sspan,
        hint="close both inputs with an explicit `select { ... }` before adding transforms after `append`",
      ),
    )
  }
  let k = out_cids.length()
  let reserved = self.collect_reserved_internal_names()
  // 1. Split shared windows / shared `SString` computes on closed left branch, then render LEFT branch.
  let stage = if !is_open_wildcard {
    match self.prepare_closed_left_setop_stage(stage, left_cids, sspan) {
      Ok(s) => s
      Err(e) => return Err(e)
    }
  } else {
    stage
  }
  let left_needs_cte = stage.has_take ||
    !stage.distinct_on.is_empty() ||
    !stage.qualifies.is_empty() ||
    (
      !is_open_wildcard &&
      self.stage_needs_global_agg_wrapper(stage, left_cids, sspan)
    )
  let left_provs : Array[(SqliteAffinityProv, SqliteCollationProv, Bool)] = []
  if !is_open_wildcard {
    for idx in 0..<k {
      left_provs.push(self.stage_col_provenance(stage, left_cids[idx], sspan))
    }
  }
  let mut left_unmat_ss : UnmatSStringKind = NoUnmatSString
  let left_sel_raw : SqlSelect = if left_needs_cte {
    let (l_cte_sel, l_pcols, _) = match
      self.render_stage_select(
        stage,
        left_cids,
        stage.has_take,
        true,
        false,
        !is_open_wildcard,
        None,
        sspan,
      ) {
      Ok(t) => t
      Err(e) => return Err(e)
    }
    let l_cte_name = match self.alloc_cte_name(sspan) {
      Ok(n) => n
      Err(e) => return Err(e)
    }
    let q_l_cte = match self.quote_ident(l_cte_name, sspan) {
      Ok(q) => q
      Err(e) => return Err(e)
    }
    let l_mat = self.cte_needs_sqlite_materialized(stage, left_cids, sspan)
    match self.push_cte(l_cte_name, Select(l_cte_sel), l_mat, sspan) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
    left_unmat_ss = classify_stage_cte_unmat_sstring(
      stage, left_cids, l_mat, sspan,
    )
    let items : Array[SqlSelectItem] = []
    if is_open_wildcard {
      items.push(Wildcard)
    } else {
      for idx in 0..<k {
        match l_pcols[idx] {
          Some(pcol) => {
            let q_p = match self.quote_ident(pcol.phys_name, sspan) {
              Ok(q) => q
              Err(e) => return Err(e)
            }
            items.push(Expr(q_p, None))
          }
          None =>
            return Err(
              SqlError::new(
                InvalidIr,
                "missing physical CTE column name for left set-op column \{idx}",
                sspan,
              ),
            )
        }
      }
    }
    {
      distinct_on: [],
      items,
      from: Some(q_l_cte),
      joins: [],
      wheres: [],
      group_by: [],
      havings: [],
      qualifies: [],
      order_by: [],
      pagination: NoPagination,
    }
  } else {
    let (sel, _, _) = match
      self.render_stage_select(
        stage,
        left_cids,
        false,
        false,
        false,
        false,
        None,
        sspan,
      ) {
      Ok(t) => t
      Err(e) => return Err(e)
    }
    left_unmat_ss = classify_stage_cte_unmat_sstring(
      stage, left_cids, false, sspan,
    )
    sel
  }
  // 2. Render RIGHT branch (keeping zero-CTE direct `SELECT` for `ExternRef` and simple anonymous `Pipeline`s;
  //    caching named `let`s and isolating `LIMIT`/`ORDER BY`/nested compounds/`Literal`/`SString` in CTEs).
  let mut right_unmat_ss : UnmatSStringKind = NoUnmatSString
  let right_provs : Array[(SqliteAffinityProv, SqliteCollationProv, Bool)] = []
  let right_sel_raw : SqlSelect = match bottom_decl.relation.kind {
    ExternRef(parts) => {
      let q_path = match
        self.quote_table_path(parts, bottom_decl.relation.span) {
        Ok(q) => q
        Err(e) => return Err(e)
      }
      if is_open_wildcard {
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
        }
      } else {
        for rel_col in bottom_decl.relation.columns {
          match rel_col {
            Single(Some(cname)) if !cname.is_empty() => ()
            _ =>
              return Err(
                SqlError::new(
                  InvalidIr,
                  "closed external table column must have a non-empty name",
                  bottom_decl.relation.span,
                ),
              )
          }
        }
        let path_key = extern_table_path_key(parts)
        let cid_to_col : Map[Int32, String] = Map([])
        for pair in bottom_tref.columns {
          match pair {
            (Single(Some(cname)), cid) if !cname.is_empty() =>
              cid_to_col.set(cid, cname)
            _ => ()
          }
        }
        let r_items : Array[SqlSelectItem] = []
        for idx in 0..<k {
          let rcid = right_cids[idx]
          let cname = match cid_to_col.get(rcid) {
            Some(c) => c
            None =>
              return Err(
                SqlError::new(
                  InvalidIr,
                  "closed right-hand external table column cid \{rcid} is missing a column name",
                  sspan,
                ),
              )
          }
          let q_col = match self.quote_ident(cname, bottom_decl.relation.span) {
            Ok(q) => q
            Err(e) => return Err(e)
          }
          r_items.push(Expr(q_col, None))
          right_provs.push(
            (ExternCol(path_key, ascii_to_lower(cname)), HasCollation, false),
          )
        }
        {
          distinct_on: [],
          items: r_items,
          from: Some(q_path),
          joins: [],
          wheres: [],
          group_by: [],
          havings: [],
          qualifies: [],
          order_by: [],
          pagination: NoPagination,
        }
      }
    }
    Pipeline(inner_trs) if bottom_decl.name is None &&
      (
        is_open_wildcard ||
        right_cids_match_tref_identity(bottom_tref, right_cids)
      ) => {
      if self.active_table_decls.contains(bottom_decl.id) {
        return Err(
          SqlError::new(
            InvalidIr,
            "cyclic table declaration dependency detected for table id \{bottom_decl.id}",
            sspan,
          ),
        )
      }
      self.active_table_decls.push(bottom_decl.id)
      let plan_res = self.plan_pipeline(
        inner_trs,
        bottom_decl.relation.span,
        true,
        false,
      )
      let _ = self.active_table_decls.pop()
      let (r_body, r_pcols, r_needs_mat, r_unmat_ss, r_wc_has_extra) = match
        plan_res {
        Ok(q) => q
        Err(e) => return Err(e)
      }
      if is_open_wildcard && r_wc_has_extra {
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "open-wildcard `\{kind.as_str()}` cannot combine a branch whose CTE projects extra hidden columns alongside `*`",
            sspan,
            hint="close both inputs with an explicit `select { ... }`",
          ),
        )
      }
      if !is_open_wildcard {
        if r_pcols.length() < k {
          return Err(
            SqlError::new(
              InvalidIr,
              "right-hand set-op pipeline returned \{r_pcols.length()} column(s), expected \{k}",
              sspan,
            ),
          )
        }
        for idx in 0..<k {
          match r_pcols[idx] {
            Some(pcol) =>
              right_provs.push(
                (pcol.affinity_prov, pcol.collation_prov, pcol.lost_affinity),
              )
            None => right_provs.push((Unknown, NoCollation, false))
          }
        }
      }
      match r_body {
        Select(rsel) if rsel.pagination is NoPagination &&
          rsel.order_by.is_empty() &&
          rsel.distinct_on.is_empty() &&
          rsel.qualifies.is_empty() &&
          !r_needs_mat => {
          right_unmat_ss = r_unmat_ss
          rsel
        }
        _ => {
          let r_cte_name = match self.alloc_cte_name(sspan) {
            Ok(n) => n
            Err(e) => return Err(e)
          }
          let q_r_cte = match self.quote_ident(r_cte_name, sspan) {
            Ok(q) => q
            Err(e) => return Err(e)
          }
          match self.push_cte(r_cte_name, r_body, r_needs_mat, sspan) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
          right_unmat_ss = if r_needs_mat { NoUnmatSString } else { r_unmat_ss }
          let items : Array[SqlSelectItem] = []
          if is_open_wildcard {
            items.push(Wildcard)
          } else {
            for idx in 0..<k {
              match r_pcols[idx] {
                Some(pcol) => {
                  let q_p = match self.quote_ident(pcol.phys_name, sspan) {
                    Ok(q) => q
                    Err(e) => return Err(e)
                  }
                  items.push(Expr(q_p, None))
                }
                None =>
                  return Err(
                    SqlError::new(
                      InvalidIr,
                      "missing physical CTE column name for right set-op column \{idx}",
                      sspan,
                    ),
                  )
              }
            }
          }
          {
            distinct_on: [],
            items,
            from: Some(q_r_cte),
            joins: [],
            wheres: [],
            group_by: [],
            havings: [],
            qualifies: [],
            order_by: [],
            pagination: NoPagination,
          }
        }
      }
    }
    _ => {
      let mat_r = match self.materialize_table_decl(bottom_decl, false, sspan) {
        Ok(m) => m
        Err(e) => return Err(e)
      }
      if is_open_wildcard && mat_r.wildcard_has_extra_cols {
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "open-wildcard `\{kind.as_str()}` cannot combine a branch whose CTE projects extra hidden columns alongside `*`",
            sspan,
            hint="close both inputs with an explicit `select { ... }`",
          ),
        )
      }
      right_unmat_ss = mat_r.unmat_sstring
      let q_r_cte = match self.quote_ident(mat_r.cte_name, sspan) {
        Ok(q) => q
        Err(e) => return Err(e)
      }
      let items : Array[SqlSelectItem] = []
      if is_open_wildcard {
        items.push(Wildcard)
      } else {
        let r_pcols = match
          map_closed_right_cids_to_pos_cols(
            bottom_tref, mat_r, right_cids, sspan,
          ) {
          Ok(cols) => cols
          Err(e) => return Err(e)
        }
        for idx in 0..<k {
          right_provs.push(
            (
              r_pcols[idx].affinity_prov,
              r_pcols[idx].collation_prov,
              r_pcols[idx].lost_affinity,
            ),
          )
          let q_p = match self.quote_ident(r_pcols[idx].phys_name, sspan) {
            Ok(q) => q
            Err(e) => return Err(e)
          }
          items.push(Expr(q_p, None))
        }
      }
      {
        distinct_on: [],
        items,
        from: Some(q_r_cte),
        joins: [],
        wheres: [],
        group_by: [],
        havings: [],
        qualifies: [],
        order_by: [],
        pagination: NoPagination,
      }
    }
  }
  // 3. Align output column names on LEFT arm (and apply SQLite per-column affinity guard when wrapping in a CTE).
  let final_left_items : Array[SqlSelectItem] = []
  let final_right_items : Array[SqlSelectItem] = []
  let out_pos_cols : Array[CtePosCol?] = []
  let used_cte_names : Map[String, Bool] = Map([])
  if is_open_wildcard {
    for it in left_sel_raw.items {
      final_left_items.push(it)
    }
    for it in right_sel_raw.items {
      final_right_items.push(it)
    }
    out_pos_cols.push(None)
  } else {
    if left_sel_raw.items.length() != k ||
      right_sel_raw.items.length() != k ||
      left_provs.length() != k ||
      right_provs.length() != k {
      return Err(
        SqlError::new(
          InvalidIr,
          "set-op branch projection length mismatch (expected \{k} columns)",
          sspan,
        ),
      )
    }
    for idx in 0..<k {
      let out_meta = match self.require_column_meta(out_cids[idx], sspan) {
        Ok(m) => m
        Err(e) => return Err(e)
      }
      let (l_aff, l_coll, l_lost) = left_provs[idx]
      let (r_aff, _, r_lost) = right_provs[idx]
      let need_sqlite_plus = self.dialect == Sqlite &&
        will_wrap_in_cte &&
        (l_lost || r_lost || !sqlite_affinities_provably_same(l_aff, r_aff))
      let out_aff : SqliteAffinityProv = if need_sqlite_plus {
        Unknown
      } else if sqlite_affinities_provably_same(l_aff, r_aff) {
        l_aff
      } else {
        Unknown
      }
      let out_lost = l_lost || r_lost || need_sqlite_plus
      if will_wrap_in_cte {
        let phys_name = match out_meta.name {
          Some(n) if !n.is_empty() &&
            !used_cte_names.contains(ascii_to_lower(n)) => {
            used_cte_names.set(ascii_to_lower(n), true)
            n
          }
          _ => self.alloc_internal_col_name(used_cte_names, reserved)
        }
        let q_phys = match self.quote_ident(phys_name, out_meta.span) {
          Ok(q) => q
          Err(e) => return Err(e)
        }
        let l_item = if need_sqlite_plus {
          wrap_select_item_unary_plus(left_sel_raw.items[idx], Some(q_phys))
        } else {
          match left_sel_raw.items[idx] {
            Expr(expr_sql, _) =>
              if expr_sql == q_phys {
                Expr(expr_sql, None)
              } else {
                Expr(expr_sql, Some(q_phys))
              }
            other => other
          }
        }
        let r_item = if need_sqlite_plus {
          wrap_select_item_unary_plus(right_sel_raw.items[idx], None)
        } else {
          right_sel_raw.items[idx]
        }
        final_left_items.push(l_item)
        final_right_items.push(r_item)
        out_pos_cols.push(
          Some({
            phys_name,
            projected_with_wildcard_same_name: false,
            lost_affinity: out_lost,
            affinity_prov: out_aff,
            collation_prov: l_coll,
          }),
        )
      } else {
        // Direct top-level compound output: align left arm alias with `out_meta.name`
        // (e.g. left `id + 1`, right `v = id + 2` -> `id + 1 AS v`, or hand-crafted RQ rename).
        let l_item = match (left_sel_raw.items[idx], out_meta.name) {
          (Expr(expr_sql, _), Some(n)) if !n.is_empty() => {
            let q_n = match self.quote_ident(n, out_meta.span) {
              Ok(q) => q
              Err(e) => return Err(e)
            }
            if expr_sql == q_n {
              Expr(expr_sql, None)
            } else {
              Expr(expr_sql, Some(q_n))
            }
          }
          (item, _) => item
        }
        final_left_items.push(l_item)
        final_right_items.push(right_sel_raw.items[idx])
        out_pos_cols.push(None)
      }
    }
  }
  let left_sel : SqlSelect = { ..left_sel_raw, items: final_left_items, }
  let right_sel : SqlSelect = { ..right_sel_raw, items: final_right_items, }
  let compound_unmat_ss = merge_unmat_sstring(left_unmat_ss, right_unmat_ss)
  match folded {
    Some((order_items, pagination)) => {
      let done_mat = is_cte &&
        self.dialect == Sqlite &&
        compound_unmat_ss != NoUnmatSString
      return Ok(
        Done(
          Compound(left_sel, [(sql_op, right_sel)], order_items, pagination),
          out_pos_cols,
          done_mat,
          if done_mat {
            NoUnmatSString
          } else {
            compound_unmat_ss
          },
        ),
      )
    }
    None => ()
  }
  // 4. Materialize compound result into a CTE and open a fresh `StageState` for downstream transforms.
  let cte_name = match self.alloc_cte_name(sspan) {
    Ok(n) => n
    Err(e) => return Err(e)
  }
  let q_cte = match self.quote_ident(cte_name, sspan) {
    Ok(q) => q
    Err(e) => return Err(e)
  }
  let compound_mat = self.dialect == Sqlite &&
    compound_unmat_ss != NoUnmatSString
  match
    self.push_cte(
      cte_name,
      Compound(left_sel, [(sql_op, right_sel)], [], NoPagination),
      compound_mat,
      sspan,
    ) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let next_unmat_ss : UnmatSStringKind = if compound_mat {
    NoUnmatSString
  } else {
    compound_unmat_ss
  }
  if is_open_wildcard {
    let out_wc = out_cids[0]
    let synth_tid = self.alloc_synth_tref_id()
    let next_active_tref_quals : Map[Int32, String] = Map([])
    next_active_tref_quals.set(synth_tid, q_cte)
    let next_wcs : Map[Int32, Int32] = Map([])
    next_wcs.set(out_wc, synth_tid)
    let next_setop_wcs : Map[Int32, Int32] = Map([])
    next_setop_wcs.set(out_wc, synth_tid)
    let next_inlined_map : Map[Int32, Int32] = Map([])
    for k_id, v_id in stage.inlined_tref_map {
      next_inlined_map.set(k_id, v_id)
    }
    match stage.inlined_setop_trefs.get(out_wc) {
      Some(outer_tids) =>
        for otid in outer_tids {
          next_inlined_map.set(otid, synth_tid)
        }
      None => ()
    }
    return Ok(
      Continue(
        StageState::new_from_cte(
          cte_name,
          q_cte,
          Map([]),
          next_active_tref_quals,
          next_inlined_map,
          stage.inlined_remapped_cids,
          next_wcs,
          Map([]),
          [],
          setop_wc_owners=next_setop_wcs,
          inlined_setop_trefs=stage.inlined_setop_trefs,
          unmat_sstring_source=next_unmat_ss,
        ),
      ),
    )
  }
  let next_src : Map[Int32, SourceColInfo] = Map([])
  for idx in 0..<k {
    match out_pos_cols[idx] {
      Some(pcol) =>
        next_src.set(out_cids[idx], {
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
    Continue(
      StageState::new_from_cte(
        cte_name,
        q_cte,
        next_src,
        Map([]),
        Map([]),
        Map([]),
        Map([]),
        Map([]),
        [],
        inlined_setop_trefs=stage.inlined_setop_trefs,
        unmat_sstring_source=next_unmat_ss,
      ),
    ),
  )
}
