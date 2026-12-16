///|
/// Exact multiset SQLite lowering for closed `remove` (`EXCEPT ALL`) and `intersect` (`INTERSECT ALL`):
/// 1. Materialize left with `ROW_NUMBER() OVER () AS _lid` (`AS MATERIALIZED`), preserving exact
///    left values, affinities, and collations.
/// 2. Materialize right (pinning branch-local `AS MATERIALIZED` if `has_unmaterialized_sstring` without
///    mutating shared `TableDecl` caches).
/// 3. Emit unified tagged stream (`+col` + optional 0-row per-column collation header preserving SQLite
///    `multiSelectCollSeq` across `Cast`/aliases/pass-throughs).
/// 4. Count right occurrences (`SUM(_side) OVER (PARTITION BY keys)`) and left duplicates
///    (`ROW_NUMBER() OVER (PARTITION BY keys, _side)`).
/// 5. Join back to left by `_lid` to recover original left columns (preserving affinity, collation,
///    64-bit integer precision, and single UDF evaluation).
fn Planner::apply_sqlite_multiset_setop(
  self : Planner,
  stage : StageState,
  kind : @rq.SetOpKind,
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
  let op_name = kind.as_str()
  let k = out_cids.length()
  // Plan child right branch FIRST so its CTEs are registered before outer CTE allocation
  // and its positional column collation provenance is available for validation.
  let mat_r = match self.materialize_table_decl(bottom_decl, false, sspan) {
    Ok(m) => m
    Err(e) => return Err(e)
  }
  let r_pcols = match
    map_closed_right_cids_to_pos_cols(bottom_tref, mat_r, right_cids, sspan) {
    Ok(cols) => cols
    Err(e) => return Err(e)
  }
  // Validate per-column SQLite collation precedence before allocating outer CTEs.
  let header_from_right : Array[Bool] = []
  let mut any_header_from_right = false
  let left_provs : Array[(SqliteAffinityProv, SqliteCollationProv, Bool)] = []
  for idx in 0..<k {
    let l_prov = self.stage_col_provenance(stage, left_cids[idx], sspan)
    let (_, l_coll, _) = l_prov
    let r_coll = r_pcols[idx].collation_prov
    left_provs.push(l_prov)
    match (l_coll, r_coll) {
      (HasCollation, _) | (NoCollation, NoCollation) =>
        header_from_right.push(false)
      (NoCollation, HasCollation) => {
        header_from_right.push(true)
        any_header_from_right = true
      }
      (OpaqueSString, NoCollation) => header_from_right.push(false)
      (OpaqueSString, HasCollation)
      | (OpaqueSString, OpaqueSString)
      | (NoCollation, OpaqueSString) =>
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "SQLite multiset `\{op_name}` cannot statically determine collation precedence involving a scalar s-string expression",
            sspan,
            hint="avoid mixing scalar s-strings with table columns in SQLite `remove`/`intersect` keys",
          ),
        )
    }
  }
  let reserved = self.collect_reserved_internal_names()
  // Step 1: Split shared windows / shared `SString` computes, then materialize Left with
  // unique `_lid = ROW_NUMBER() OVER ()` (`AS MATERIALIZED`).
  let stage = match
    self.prepare_closed_left_setop_stage(stage, left_cids, sspan) {
    Ok(s) => s
    Err(e) => return Err(e)
  }
  let left_needs_base_cte = stage.has_take ||
    stage.has_aggregate ||
    !stage.window_computes.is_empty() ||
    self.stage_needs_global_agg_wrapper(stage, left_cids, sspan)
  let mut cur_left = stage
  if left_needs_base_cte {
    let (base_sel, base_pcols, _) = match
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
    let base_cte_name = match self.alloc_cte_name(sspan) {
      Ok(n) => n
      Err(e) => return Err(e)
    }
    let q_base = match self.quote_ident(base_cte_name, sspan) {
      Ok(q) => q
      Err(e) => return Err(e)
    }
    let base_mat = self.cte_needs_sqlite_materialized(stage, left_cids, sspan)
    match self.push_cte(base_cte_name, Select(base_sel), base_mat, sspan) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
    let next_src : Map[Int32, SourceColInfo] = Map([])
    for idx in 0..<k {
      match base_pcols[idx] {
        Some(pcol) =>
          next_src.set(left_cids[idx], {
            phys_name: pcol.phys_name,
            table_qualifier: q_base,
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
              "missing physical CTE column name for left set-op cid \{left_cids[idx]}",
              sspan,
            ),
          )
      }
    }
    cur_left = StageState::new_from_cte(
      base_cte_name,
      q_base,
      next_src,
      Map([]),
      Map([]),
      Map([]),
      Map([]),
      Map([]),
      [],
      inlined_setop_trefs=stage.inlined_setop_trefs,
      unmat_sstring_source=classify_stage_cte_unmat_sstring(
        stage, left_cids, base_mat, sspan,
      ),
    )
  }
  let lid_synth_cid = self.alloc_synth_cid()
  let (l_num_sel, l_num_pcols, lid_phys_opt) = match
    self.render_stage_select(
      cur_left,
      left_cids,
      false,
      true,
      false,
      false,
      Some(("ROW_NUMBER() OVER ()", lid_synth_cid)),
      sspan,
    ) {
    Ok(t) => t
    Err(e) => return Err(e)
  }
  let lid_phys = match lid_phys_opt {
    Some(p) => p
    None =>
      return Err(
        SqlError::new(
          InvalidIr,
          "missing physical CTE column name for SQLite set-op row id",
          sspan,
        ),
      )
  }
  let l_num_cte = match self.alloc_cte_name(sspan) {
    Ok(n) => n
    Err(e) => return Err(e)
  }
  let q_l_num = match self.quote_ident(l_num_cte, sspan) {
    Ok(q) => q
    Err(e) => return Err(e)
  }
  match self.push_cte(l_num_cte, Select(l_num_sel), true, sspan) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let l_phys_names : Array[String] = []
  let l_q_names : Array[String] = []
  let used_internal : Map[String, Bool] = Map([])
  used_internal.set(ascii_to_lower(lid_phys), true)
  for idx in 0..<k {
    match l_num_pcols[idx] {
      Some(pcol) => {
        l_phys_names.push(pcol.phys_name)
        used_internal.set(ascii_to_lower(pcol.phys_name), true)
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
            "missing physical CTE column name for numbered left set-op column \{idx}",
            sspan,
          ),
        )
    }
  }
  // Step 2: Pin branch-local `AS MATERIALIZED` on right if `mat_r.unmat_sstring != NoUnmatSString`
  // (never mutating shared `mat_r` in cache).
  let mut r_cte_name = mat_r.cte_name
  let r_phys_names : Array[String] = []
  let r_q_names : Array[String] = []
  if mat_r.unmat_sstring != NoUnmatSString {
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
      r_phys_names.push(out_phys)
      r_q_names.push(q_out)
      used_internal.set(ascii_to_lower(out_phys), true)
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
      let p = r_pcols[idx].phys_name
      r_phys_names.push(p)
      used_internal.set(ascii_to_lower(p), true)
      let qn = match self.quote_ident(p, sspan) {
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
  let q_lid = match self.quote_ident(lid_phys, sspan) {
    Ok(q) => q
    Err(e) => return Err(e)
  }
  let side_phys = self.alloc_internal_col_name(used_internal, reserved)
  let rcnt_phys = self.alloc_internal_col_name(used_internal, reserved)
  let lrn_phys = self.alloc_internal_col_name(used_internal, reserved)
  let q_side = match self.quote_ident(side_phys, sspan) {
    Ok(q) => q
    Err(e) => return Err(e)
  }
  let q_rcnt = match self.quote_ident(rcnt_phys, sspan) {
    Ok(q) => q
    Err(e) => return Err(e)
  }
  let q_lrn = match self.quote_ident(lrn_phys, sspan) {
    Ok(q) => q
    Err(e) => return Err(e)
  }
  // Step 3: Emit unified tagged stream CTE `table_tagged` (`+col` + optional 0-row collation header).
  let left_arm_items : Array[SqlSelectItem] = []
  let right_arm_items : Array[SqlSelectItem] = []
  for idx in 0..<k {
    left_arm_items.push(Expr("+(" + l_q_names[idx] + ")", Some(l_q_names[idx])))
    right_arm_items.push(
      Expr("+(" + r_q_names[idx] + ")", Some(l_q_names[idx])),
    )
  }
  left_arm_items.push(Expr("0", Some(q_side)))
  left_arm_items.push(Expr(q_lid, None))
  right_arm_items.push(Expr("1", Some(q_side)))
  right_arm_items.push(Expr("NULL", Some(q_lid)))
  let left_arm : SqlSelect = {
    distinct_on: [],
    items: left_arm_items,
    from: Some(q_l_num),
    joins: [],
    wheres: [],
    group_by: [],
    havings: [],
    qualifies: [],
    order_by: [],
    pagination: NoPagination,
  }
  let right_arm : SqlSelect = {
    distinct_on: [],
    items: right_arm_items,
    from: Some(q_r_cte),
    joins: [],
    wheres: [],
    group_by: [],
    havings: [],
    qualifies: [],
    order_by: [],
    pagination: NoPagination,
  }
  let tagged_body : SqlBody = if any_header_from_right {
    let mut need_left_hdr = false
    for is_r in header_from_right {
      if !is_r {
        need_left_hdr = true
        break
      }
    }
    let hdr_from = if need_left_hdr {
      q_l_num + ", " + q_r_cte
    } else {
      q_r_cte
    }
    let hdr_items : Array[SqlSelectItem] = []
    for idx in 0..<k {
      let col_expr = if header_from_right[idx] {
        "+(" + q_r_cte + "." + r_q_names[idx] + ")"
      } else {
        "+(" + q_l_num + "." + l_q_names[idx] + ")"
      }
      hdr_items.push(Expr(col_expr, Some(l_q_names[idx])))
    }
    hdr_items.push(Expr("2", Some(q_side)))
    hdr_items.push(Expr("NULL", Some(q_lid)))
    let hdr_arm : SqlSelect = {
      distinct_on: [],
      items: hdr_items,
      from: Some(hdr_from),
      joins: [],
      wheres: ["0"],
      group_by: [],
      havings: [],
      qualifies: [],
      order_by: [],
      pagination: NoPagination,
    }
    Compound(
      hdr_arm,
      [(UnionAll, left_arm), (UnionAll, right_arm)],
      [],
      NoPagination,
    )
  } else {
    Compound(left_arm, [(UnionAll, right_arm)], [], NoPagination)
  }
  let tagged_cte = match self.alloc_cte_name(sspan) {
    Ok(n) => n
    Err(e) => return Err(e)
  }
  let q_tagged = match self.quote_ident(tagged_cte, sspan) {
    Ok(q) => q
    Err(e) => return Err(e)
  }
  match self.push_cte(tagged_cte, tagged_body, false, sspan) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  // Step 4: Emit `table_counted` computing `SUM(_side) OVER (PARTITION BY keys)` and
  //         `ROW_NUMBER() OVER (PARTITION BY keys, _side)`.
  let part_sb = StringBuilder()
  for idx in 0..<k {
    if idx > 0 {
      part_sb.write_string(", ")
    }
    part_sb.write_string(l_q_names[idx])
  }
  let part_keys = part_sb.to_string()
  let counted_items : Array[SqlSelectItem] = [
    Expr(q_lid, None),
    Expr(q_side, None),
    Expr(
      "SUM(" + q_side + ") OVER (PARTITION BY " + part_keys + ")",
      Some(q_rcnt),
    ),
    Expr(
      "ROW_NUMBER() OVER (PARTITION BY " + part_keys + ", " + q_side + ")",
      Some(q_lrn),
    ),
  ]
  let counted_cte = match self.alloc_cte_name(sspan) {
    Ok(n) => n
    Err(e) => return Err(e)
  }
  let q_counted = match self.quote_ident(counted_cte, sspan) {
    Ok(q) => q
    Err(e) => return Err(e)
  }
  match
    self.push_cte(
      counted_cte,
      Select({
        distinct_on: [],
        items: counted_items,
        from: Some(q_tagged),
        joins: [],
        wheres: [],
        group_by: [],
        havings: [],
        qualifies: [],
        order_by: [],
        pagination: NoPagination,
      }),
      false,
      sspan,
    ) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  // Step 5: Join back to `table_l_num` on `_lid` recovering original left columns, affinities, and collations.
  let cmp_op = match kind {
    Remove => " > "
    Intersect => " <= "
    Append => " > "
  }
  let join_back_wheres : Array[String] = [
    q_counted + "." + q_side + " = 0",
    q_counted + "." + q_lrn + cmp_op + q_counted + "." + q_rcnt,
  ]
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
    let expr_sql = q_l_num + "." + l_q_names[idx]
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
  let join_back_sel : SqlSelect = {
    distinct_on: [],
    items: out_items,
    from: Some(q_l_num),
    joins: [
      {
        side: Inner,
        is_cross: false,
        table_sql: q_counted,
        on_sql: q_l_num + "." + q_lid + " = " + q_counted + "." + q_lid,
      },
    ],
    wheres: join_back_wheres,
    group_by: [],
    havings: [],
    qualifies: [],
    order_by: [],
    pagination: NoPagination,
  }
  if is_terminal_identity {
    return Ok(Done(Select(join_back_sel), out_pos_cols, false, NoUnmatSString))
  }
  let res_cte = match self.alloc_cte_name(sspan) {
    Ok(n) => n
    Err(e) => return Err(e)
  }
  let q_res = match self.quote_ident(res_cte, sspan) {
    Ok(q) => q
    Err(e) => return Err(e)
  }
  match self.push_cte(res_cte, Select(join_back_sel), false, sspan) {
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
/// Exact 2-CTE no-`_lid` multiset lowering for closed `remove` (`EXCEPT ALL`) and
/// `intersect` (`INTERSECT ALL`) on distributed/non-materializing CTE dialects
/// (`Clickhouse` and `Bigquery`), where scanning a `_lid`-numbered CTE twice would
/// produce mismatched row numbers across parallel scans:
/// 1. `table_0` (tagged): `SELECT c1..ck, 0 AS _expr_0 FROM <left> UNION ALL SELECT r1..rk, 1 AS _expr_0 FROM <right>`
///    (pre-wrapping left/right in a CTE only when the branch has `LIMIT`, `QUALIFY`, global-agg guard, or compound body).
/// 2. `table_1` (counted): `SELECT c1..ck, _expr_0, SUM(_expr_0) OVER (PARTITION BY c1..ck) AS _expr_1, ROW_NUMBER() OVER (PARTITION BY c1..ck, _expr_0 ORDER BY _expr_0) AS _expr_2 FROM table_0`.
/// 3. Outer query: `SELECT c1..ck FROM table_1 WHERE _expr_0 = 0 AND _expr_2 > _expr_1` (or `<=` for `Intersect`).
fn Planner::apply_window_multiset_setop(
  self : Planner,
  stage : StageState,
  kind : @rq.SetOpKind,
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
  // 1. Prepare and render LEFT branch (pre-wrapping in a CTE only if LIMIT/QUALIFY/DISTINCT ON/global-agg requires isolation).
  let stage = match
    self.prepare_closed_left_setop_stage(stage, left_cids, sspan) {
    Ok(s) => s
    Err(e) => return Err(e)
  }
  let left_needs_cte = stage.has_take ||
    !stage.distinct_on.is_empty() ||
    !stage.qualifies.is_empty() ||
    self.stage_needs_global_agg_wrapper(stage, left_cids, sspan)
  let left_sel_raw : SqlSelect = if left_needs_cte {
    let (l_cte_sel, l_pcols, _) = match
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
    match self.push_cte(l_cte_name, Select(l_cte_sel), false, sspan) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
    let items : Array[SqlSelectItem] = []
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
    sel
  }
  // 2. Render RIGHT branch (direct SELECT when simple; CTE only when LIMIT/ORDER BY/QUALIFY/compound/named-let requires it).
  let right_sel_raw : SqlSelect = match bottom_decl.relation.kind {
    ExternRef(parts) => {
      let q_path = match
        self.quote_table_path(parts, bottom_decl.relation.span) {
        Ok(q) => q
        Err(e) => return Err(e)
      }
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
    Pipeline(inner_trs) if bottom_decl.name is None &&
      right_cids_match_tref_identity(bottom_tref, right_cids) => {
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
      let (r_body, r_pcols, _, _, _) = match plan_res {
        Ok(q) => q
        Err(e) => return Err(e)
      }
      if r_pcols.length() < k {
        return Err(
          SqlError::new(
            InvalidIr,
            "right-hand set-op pipeline returned \{r_pcols.length()} column(s), expected \{k}",
            sspan,
          ),
        )
      }
      match r_body {
        Select(rsel) if rsel.pagination is NoPagination &&
          rsel.order_by.is_empty() &&
          rsel.distinct_on.is_empty() &&
          rsel.qualifies.is_empty() => rsel
        _ => {
          let r_cte_name = match self.alloc_cte_name(sspan) {
            Ok(n) => n
            Err(e) => return Err(e)
          }
          let q_r_cte = match self.quote_ident(r_cte_name, sspan) {
            Ok(q) => q
            Err(e) => return Err(e)
          }
          match self.push_cte(r_cte_name, r_body, false, sspan) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
          let items : Array[SqlSelectItem] = []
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
      let q_r_cte = match self.quote_ident(mat_r.cte_name, sspan) {
        Ok(q) => q
        Err(e) => return Err(e)
      }
      let r_pcols = match
        map_closed_right_cids_to_pos_cols(bottom_tref, mat_r, right_cids, sspan) {
        Ok(cols) => cols
        Err(e) => return Err(e)
      }
      let items : Array[SqlSelectItem] = []
      for idx in 0..<k {
        let q_p = match self.quote_ident(r_pcols[idx].phys_name, sspan) {
          Ok(q) => q
          Err(e) => return Err(e)
        }
        items.push(Expr(q_p, None))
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
  if left_sel_raw.items.length() != k || right_sel_raw.items.length() != k {
    return Err(
      SqlError::new(
        InvalidIr,
        "set-op branch projection length mismatch (expected \{k} columns)",
        sspan,
      ),
    )
  }
  // 3. Allocate unique column names for the k output columns + 3 internal window-count columns.
  let used_names : Map[String, Bool] = Map([])
  let phys_names : Array[String] = []
  let q_phys_names : Array[String] = []
  let out_metas : Array[@rq.ColumnMeta] = []
  for idx in 0..<k {
    let out_meta = match self.require_column_meta(out_cids[idx], sspan) {
      Ok(m) => m
      Err(e) => return Err(e)
    }
    out_metas.push(out_meta)
    let phys = match out_meta.name {
      Some(n) if !n.is_empty() && !used_names.contains(ascii_to_lower(n)) => {
        used_names.set(ascii_to_lower(n), true)
        n
      }
      _ => self.alloc_internal_col_name(used_names, reserved)
    }
    let q_phys = match self.quote_ident(phys, out_meta.span) {
      Ok(q) => q
      Err(e) => return Err(e)
    }
    phys_names.push(phys)
    q_phys_names.push(q_phys)
  }
  let side_phys = self.alloc_internal_col_name(used_names, reserved)
  let q_side = match self.quote_ident(side_phys, sspan) {
    Ok(q) => q
    Err(e) => return Err(e)
  }
  let rcnt_phys = self.alloc_internal_col_name(used_names, reserved)
  let q_rcnt = match self.quote_ident(rcnt_phys, sspan) {
    Ok(q) => q
    Err(e) => return Err(e)
  }
  let lrn_phys = self.alloc_internal_col_name(used_names, reserved)
  let q_lrn = match self.quote_ident(lrn_phys, sspan) {
    Ok(q) => q
    Err(e) => return Err(e)
  }
  // 4. CTE 1 (`table_0`): tagged UNION ALL stream (left = 0, right = 1).
  let tagged_left_items : Array[SqlSelectItem] = []
  let tagged_right_items : Array[SqlSelectItem] = []
  for idx in 0..<k {
    let q_phys = q_phys_names[idx]
    let l_item = match left_sel_raw.items[idx] {
      Expr(expr_sql, _) =>
        if expr_sql == q_phys {
          Expr(expr_sql, None)
        } else {
          Expr(expr_sql, Some(q_phys))
        }
      other => other
    }
    tagged_left_items.push(l_item)
    tagged_right_items.push(right_sel_raw.items[idx])
  }
  tagged_left_items.push(Expr("0", Some(q_side)))
  tagged_right_items.push(Expr("1", Some(q_side)))
  let tagged_cte = match self.alloc_cte_name(sspan) {
    Ok(n) => n
    Err(e) => return Err(e)
  }
  let q_tagged = match self.quote_ident(tagged_cte, sspan) {
    Ok(q) => q
    Err(e) => return Err(e)
  }
  match
    self.push_cte(
      tagged_cte,
      Compound(
        { ..left_sel_raw, items: tagged_left_items, },
        [(UnionAll, { ..right_sel_raw, items: tagged_right_items, })],
        [],
        NoPagination,
      ),
      false,
      sspan,
    ) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  // 5. Dialect-specific multiset counting:
  //    - `Bigquery`: Scan `table_0` STRICTLY ONCE via `GROUP BY c1..ck` (supports `FLOAT64`,
  //      `NULL`, `NaN`, `STRUCT`, and `ARRAY` without `PARTITION BY` or `IS NOT DISTINCT FROM`,
  //      and never re-evaluates volatile left expressions like `GENERATE_UUID()`), filter to
  //      positive multiplicity via `HAVING`, and expand rows using 2-level correlated
  //      `CROSS JOIN UNNEST(GENERATE_ARRAY(...))` (avoiding the 1,048,575 array limit).
  //    - `Clickhouse`: ClickHouse natively supports `PARTITION BY Float64`, so compute
  //      `SUM(_side) OVER (PARTITION BY c1..ck)` and `ROW_NUMBER() OVER (PARTITION BY c1..ck, _side ORDER BY _side)`.
  let is_terminal_identity = if setop_idx + 1 == last_idx {
    match transforms[last_idx] {
      Select(final_cids) => final_cids == out_cids
      _ => false
    }
  } else {
    false
  }
  if self.dialect == Bigquery {
    let q_cnt = q_rcnt
    let q_chunk = q_lrn
    let idx_phys = self.alloc_internal_col_name(used_names, reserved)
    let q_idx = match self.quote_ident(idx_phys, sspan) {
      Ok(q) => q
      Err(e) => return Err(e)
    }
    let cnt_expr = match kind {
      Remove | Append => "SUM(CASE WHEN " + q_side + " = 0 THEN 1 ELSE -1 END)"
      Intersect =>
        "LEAST(SUM(CASE WHEN " +
        q_side +
        " = 0 THEN 1 ELSE 0 END), SUM(CASE WHEN " +
        q_side +
        " = 1 THEN 1 ELSE 0 END))"
    }
    let group_items : Array[SqlSelectItem] = []
    let group_by_cols : Array[String] = []
    for idx in 0..<k {
      group_items.push(Expr(q_phys_names[idx], None))
      group_by_cols.push(q_phys_names[idx])
    }
    group_items.push(Expr(cnt_expr, Some(q_cnt)))
    let grouped_cte = match self.alloc_cte_name(sspan) {
      Ok(n) => n
      Err(e) => return Err(e)
    }
    let q_grouped = match self.quote_ident(grouped_cte, sspan) {
      Ok(q) => q
      Err(e) => return Err(e)
    }
    match
      self.push_cte(
        grouped_cte,
        Select({
          distinct_on: [],
          items: group_items,
          from: Some(q_tagged),
          joins: [],
          wheres: [],
          group_by: group_by_cols,
          havings: [cnt_expr + " > 0"],
          qualifies: [],
          order_by: [],
          pagination: NoPagination,
        }),
        false,
        sspan,
      ) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
    let emit_as_cte = !is_terminal_identity || is_cte
    let out_items : Array[SqlSelectItem] = []
    let out_pos_cols : Array[CtePosCol?] = []
    for idx in 0..<k {
      let out_meta = out_metas[idx]
      let q_phys = q_phys_names[idx]
      if emit_as_cte {
        out_items.push(Expr(q_phys, None))
        out_pos_cols.push(
          Some({
            phys_name: phys_names[idx],
            projected_with_wildcard_same_name: false,
            lost_affinity: false,
            affinity_prov: Unknown,
            collation_prov: NoCollation,
          }),
        )
      } else {
        match out_meta.name {
          Some(n) if !n.is_empty() && n != phys_names[idx] => {
            let q_out = match self.quote_ident(n, out_meta.span) {
              Ok(q) => q
              Err(e) => return Err(e)
            }
            out_items.push(Expr(q_phys, Some(q_out)))
          }
          _ => out_items.push(Expr(q_phys, None))
        }
        out_pos_cols.push(None)
      }
    }
    let chunk_unnest = "UNNEST(GENERATE_ARRAY(0, DIV(" +
      q_cnt +
      " - 1, 1000000))) AS " +
      q_chunk
    let elem_unnest = "UNNEST(GENERATE_ARRAY(1, LEAST(1000000, " +
      q_cnt +
      " - " +
      q_chunk +
      " * 1000000))) AS " +
      q_idx
    let bq_outer_sel : SqlSelect = {
      distinct_on: [],
      items: out_items,
      from: Some(q_grouped),
      joins: [
        { side: Inner, is_cross: true, table_sql: chunk_unnest, on_sql: "", },
        { side: Inner, is_cross: true, table_sql: elem_unnest, on_sql: "", },
      ],
      wheres: [],
      group_by: [],
      havings: [],
      qualifies: [],
      order_by: [],
      pagination: NoPagination,
    }
    if is_terminal_identity {
      return Ok(Done(Select(bq_outer_sel), out_pos_cols, false, NoUnmatSString))
    }
    let res_cte = match self.alloc_cte_name(sspan) {
      Ok(n) => n
      Err(e) => return Err(e)
    }
    let q_res = match self.quote_ident(res_cte, sspan) {
      Ok(q) => q
      Err(e) => return Err(e)
    }
    match self.push_cte(res_cte, Select(bq_outer_sel), false, sspan) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
    let next_src : Map[Int32, SourceColInfo] = Map([])
    for idx in 0..<k {
      next_src.set(out_cids[idx], {
        phys_name: phys_names[idx],
        table_qualifier: q_res,
        skip_when_wildcard_selected: false,
        owner_tref_id: None,
        lost_affinity: false,
        affinity_prov: Unknown,
        collation_prov: NoCollation,
      })
    }
    return Ok(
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
  // ClickHouse: CTE 2 (`table_1`) computes per-key right count + per-(key, side) row number.
  let pk_sb = StringBuilder()
  for idx in 0..<k {
    if idx > 0 {
      pk_sb.write_string(", ")
    }
    pk_sb.write_string(q_phys_names[idx])
  }
  let part_keys_sql = pk_sb.to_string()
  let counted_items : Array[SqlSelectItem] = []
  for idx in 0..<k {
    counted_items.push(Expr(q_phys_names[idx], None))
  }
  counted_items.push(Expr(q_side, None))
  let sum_side_arg = if self.dialect == Mssql {
    "CAST(" + q_side + " AS BIGINT)"
  } else {
    q_side
  }
  counted_items.push(
    Expr(
      "SUM(" + sum_side_arg + ") OVER (PARTITION BY " + part_keys_sql + ")",
      Some(q_rcnt),
    ),
  )
  counted_items.push(
    Expr(
      "ROW_NUMBER() OVER (PARTITION BY " +
      part_keys_sql +
      ", " +
      q_side +
      " ORDER BY " +
      q_side +
      ")",
      Some(q_lrn),
    ),
  )
  let counted_cte = match self.alloc_cte_name(sspan) {
    Ok(n) => n
    Err(e) => return Err(e)
  }
  let q_counted = match self.quote_ident(counted_cte, sspan) {
    Ok(q) => q
    Err(e) => return Err(e)
  }
  match
    self.push_cte(
      counted_cte,
      Select({
        distinct_on: [],
        items: counted_items,
        from: Some(q_tagged),
        joins: [],
        wheres: [],
        group_by: [],
        havings: [],
        qualifies: [],
        order_by: [],
        pagination: NoPagination,
      }),
      false,
      sspan,
    ) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  // 6. Emit direct outer SELECT when terminal identity, or continue stage reading FROM `counted_cte`.
  if is_terminal_identity {
    let cmp_op = match kind {
      Remove => " > "
      Intersect => " <= "
      Append => " > "
    }
    let out_items : Array[SqlSelectItem] = []
    let out_pos_cols : Array[CtePosCol?] = []
    for idx in 0..<k {
      let out_meta = out_metas[idx]
      let q_phys = q_phys_names[idx]
      if is_cte {
        out_items.push(Expr(q_phys, None))
        out_pos_cols.push(
          Some({
            phys_name: phys_names[idx],
            projected_with_wildcard_same_name: false,
            lost_affinity: false,
            affinity_prov: Unknown,
            collation_prov: NoCollation,
          }),
        )
      } else {
        match out_meta.name {
          Some(n) if !n.is_empty() && n != phys_names[idx] => {
            let q_out = match self.quote_ident(n, out_meta.span) {
              Ok(q) => q
              Err(e) => return Err(e)
            }
            out_items.push(Expr(q_phys, Some(q_out)))
          }
          _ => out_items.push(Expr(q_phys, None))
        }
        out_pos_cols.push(None)
      }
    }
    let outer_sel : SqlSelect = {
      distinct_on: [],
      items: out_items,
      from: Some(q_counted),
      joins: [],
      wheres: [q_side + " = 0", q_lrn + cmp_op + q_rcnt],
      group_by: [],
      havings: [],
      qualifies: [],
      order_by: [],
      pagination: NoPagination,
    }
    return Ok(Done(Select(outer_sel), out_pos_cols, false, NoUnmatSString))
  }
  let side_cid = self.alloc_synth_cid()
  let rcnt_cid = self.alloc_synth_cid()
  let lrn_cid = self.alloc_synth_cid()
  let next_src : Map[Int32, SourceColInfo] = Map([])
  for idx in 0..<k {
    next_src.set(out_cids[idx], {
      phys_name: phys_names[idx],
      table_qualifier: q_counted,
      skip_when_wildcard_selected: false,
      owner_tref_id: None,
      lost_affinity: false,
      affinity_prov: Unknown,
      collation_prov: NoCollation,
    })
  }
  next_src.set(side_cid, {
    phys_name: side_phys,
    table_qualifier: q_counted,
    skip_when_wildcard_selected: false,
    owner_tref_id: None,
    lost_affinity: false,
    affinity_prov: KnownNone,
    collation_prov: NoCollation,
  })
  next_src.set(rcnt_cid, {
    phys_name: rcnt_phys,
    table_qualifier: q_counted,
    skip_when_wildcard_selected: false,
    owner_tref_id: None,
    lost_affinity: false,
    affinity_prov: KnownNone,
    collation_prov: NoCollation,
  })
  next_src.set(lrn_cid, {
    phys_name: lrn_phys,
    table_qualifier: q_counted,
    skip_when_wildcard_selected: false,
    owner_tref_id: None,
    lost_affinity: false,
    affinity_prov: KnownNone,
    collation_prov: NoCollation,
  })
  let next_stage = StageState::new_from_cte(
    counted_cte,
    q_counted,
    next_src,
    Map([]),
    Map([]),
    Map([]),
    Map([]),
    Map([]),
    [],
    inlined_setop_trefs=stage.inlined_setop_trefs,
  )
  next_stage.wheres.push({
    kind: Binary(Eq, { kind: ColumnRef(side_cid), span: sspan, }, {
      kind: Literal(Int("0")),
      span: sspan,
    }),
    span: sspan,
  })
  let cmp_binop : @syntax.BinaryOp = match kind {
    Remove => Gt
    Intersect => Lte
    Append => Gt
  }
  next_stage.wheres.push({
    kind: Binary(cmp_binop, { kind: ColumnRef(lrn_cid), span: sspan, }, {
      kind: ColumnRef(rcnt_cid),
      span: sspan,
    }),
    span: sspan,
  })
  Ok(Continue(next_stage))
}
