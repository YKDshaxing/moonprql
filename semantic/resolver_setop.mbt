///|
/// `join [side:inner|left|right|full] <relation> (<condition>)`
fn Resolver::apply_join(
  self : Resolver,
  state : PipelineState,
  args : Array[@syntax.Expr],
  named_args : Array[@syntax.NamedArg],
  ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[PipelineState, SemanticError] {
  let mut side : @rq.JoinSide = Inner
  let mut saw_side = false
  for na in named_args {
    match na.name {
      "side" => {
        if saw_side {
          return Err(
            SemanticError::new(
              DuplicateNamedArg,
              "duplicate `side` named argument in `join`",
              na.span,
            ),
          )
        }
        saw_side = true
        let (side_expr, _) = match self.unwrap_syntax_arg(na.value, ctx) {
          Ok(pair) => pair
          Err(e) => return Err(e)
        }
        side = match side_expr.kind {
          Ident(["inner"]) => Inner
          Ident(["left"]) => Left
          Ident(["right"]) => Right
          Ident(["full"]) => Full
          _ =>
            return Err(
              SemanticError::new(
                InvalidArgument,
                "invalid `join` side; expected `inner`, `left`, `right`, or `full`",
                na.value.span,
              ),
            )
        }
      }
      other =>
        return Err(
          SemanticError::new(
            UnknownNamedArg,
            "unknown named argument `\{other}` in `join`",
            na.span,
            hint="the only named argument accepted by `join` is `side`",
          ),
        )
    }
  }
  if args.length() == 1 {
    return Err(
      SemanticError::new(
        MissingJoinCondition,
        "`join` requires a join condition as its second argument",
        span,
        hint="add a condition such as `(==id)` or `(this.dept_id == that.id)`",
      ),
    )
  }
  if args.length() != 2 {
    return Err(
      SemanticError::new(
        InvalidArity,
        "`join` expects 2 positional arguments (`table` and `condition`), got \{args.length()}",
        span,
      ),
    )
  }
  let (right_tref, right_frame, right_scope) = match
    self.resolve_relation_arg(args[0], ctx, true) {
    Ok(pair) => pair
    Err(e) => return Err(e)
  }
  let left_frame = state.frame
  let left_scope = state.scope
  let dummy : Array[@rq.Transform] = []
  let cond_lowered = match
    self.lower_expr(
      args[1],
      left_frame,
      left_scope,
      dummy,
      Join({ frame: left_frame, scope: left_scope, }, {
        frame: right_frame,
        scope: right_scope,
      }),
      ctx,
    ) {
    Ok(l) => l
    Err(e) => return Err(e)
  }
  state.transforms.push(Join(side, right_tref, cond_lowered.expr, span))
  // Merge left and right frames; count every added column against `max_expansion_steps`
  // to intercept exponential column-width join bombs (`t1 = t0 join t0`).
  let merged_cols : Array[FrameColumn] = []
  for fc in left_frame.columns {
    match self.step(span) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
    merged_cols.push(fc)
  }
  for fc in right_frame.columns {
    match self.step(span) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
    merged_cols.push(fc)
  }
  let merged_inputs : Array[FrameInput] = []
  for inp in left_frame.inputs {
    merged_inputs.push(inp)
  }
  for inp in right_frame.inputs {
    merged_inputs.push(inp)
  }
  let merged_frame : Frame = {
    columns: merged_cols,
    inputs: merged_inputs,
    sort: left_frame.sort,
    partition: left_frame.partition,
    window_frame: left_frame.window_frame,
  }
  state.frame = merged_frame
  state.scope = self.combine_join_scopes(merged_frame, left_scope, right_scope)
  Ok(state)
}

///|
/// `append` (`UNION ALL`), `remove` (`EXCEPT`), and `intersect` (`INTERSECT`).
fn Resolver::apply_set_op(
  self : Resolver,
  state : PipelineState,
  kind : @rq.SetOpKind,
  args : Array[@syntax.Expr],
  named_args : Array[@syntax.NamedArg],
  ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[PipelineState, SemanticError] {
  let op_name = match kind {
    Append => "append"
    Remove => "remove"
    Intersect => "intersect"
  }
  match reject_named_args(op_name, named_args) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  if args.length() != 1 {
    return Err(
      SemanticError::new(
        InvalidArity,
        "`\{op_name}` expects 1 argument, got \{args.length()}",
        span,
      ),
    )
  }
  let (bottom_tref, bottom_frame, _bottom_scope) = match
    self.resolve_relation_arg(args[0], ctx, true) {
    Ok(pair) => pair
    Err(e) => return Err(e)
  }
  let top_frame = state.frame
  let top_closed = top_frame.is_closed()
  let bottom_closed = bottom_frame.is_closed()
  let mapping : Array[(Int32, Int32, Int32)] = []
  let new_cols : Array[FrameColumn] = []
  if top_closed && bottom_closed {
    if top_frame.columns.is_empty() ||
      top_frame.columns.length() != bottom_frame.columns.length() {
      return Err(
        SemanticError::new(
          InvalidSetOp,
          "`\{op_name}` requires both sides to have the same number of columns (left has \{top_frame.columns.length()}, right has \{bottom_frame.columns.length()})",
          span,
        ),
      )
    }
    for i in 0..<top_frame.columns.length() {
      let (l_name, l_cid) = match top_frame.columns[i] {
        Single(n, c, _) => (n, c)
        All(_, _, _, c) => (None, c)
      }
      let (r_name, r_cid) = match bottom_frame.columns[i] {
        Single(n, c, _) => (n, c)
        All(_, _, _, c) => (None, c)
      }
      let out_name = match l_name {
        Some(_) => l_name
        None => r_name
      }
      let out_cid = match
        self.alloc_column(out_name, SetOp(kind, l_cid, r_cid), span) {
        Ok(c) => c
        Err(e) => return Err(e)
      }
      mapping.push((out_cid, l_cid, r_cid))
      new_cols.push(Single(out_name, out_cid, None))
    }
  } else if top_closed {
    // Top is closed; bottom contains wildcard. Pair each top column against bottom's
    // positional column if available, falling back to bottom's wildcard cid.
    let bottom_wc_cid = find_first_wildcard_cid(bottom_frame)
    for i in 0..<top_frame.columns.length() {
      let (l_name, l_cid) = match top_frame.columns[i] {
        Single(n, c, _) => (n, c)
        All(_, _, _, c) => (None, c)
      }
      let r_cid = if i < bottom_frame.columns.length() {
        match bottom_frame.columns[i] {
          Single(_, c, _) => c
          All(_, _, _, c) => c
        }
      } else {
        bottom_wc_cid
      }
      let out_cid = match
        self.alloc_column(l_name, SetOp(kind, l_cid, r_cid), span) {
        Ok(c) => c
        Err(e) => return Err(e)
      }
      mapping.push((out_cid, l_cid, r_cid))
      new_cols.push(Single(l_name, out_cid, None))
    }
  } else if bottom_closed {
    // Top contains wildcard; bottom is closed. Use bottom's column schema.
    let top_wc_cid = find_first_wildcard_cid(top_frame)
    for i in 0..<bottom_frame.columns.length() {
      let (r_name, r_cid) = match bottom_frame.columns[i] {
        Single(n, c, _) => (n, c)
        All(_, _, _, c) => (None, c)
      }
      let l_cid = if i < top_frame.columns.length() {
        match top_frame.columns[i] {
          Single(_, c, _) => c
          All(_, _, _, c) => c
        }
      } else {
        top_wc_cid
      }
      let out_cid = match
        self.alloc_column(r_name, SetOp(kind, l_cid, r_cid), span) {
        Ok(c) => c
        Err(e) => return Err(e)
      }
      mapping.push((out_cid, l_cid, r_cid))
      new_cols.push(Single(r_name, out_cid, None))
    }
  } else {
    // Both sides contain wildcards (e.g. `from a | append b`).
    let bottom_wc_cid = find_first_wildcard_cid(bottom_frame)
    for fc in top_frame.columns {
      match fc {
        Single(name, l_cid, _) => {
          let r_cid = match name {
            Some(col_name) =>
              match bottom_frame.find_single(col_name) {
                FoundSingle(bcid, _, _) => bcid
                _ => bottom_wc_cid
              }
            None => bottom_wc_cid
          }
          let out_cid = match
            self.alloc_column(name, SetOp(kind, l_cid, r_cid), span) {
            Ok(c) => c
            Err(e) => return Err(e)
          }
          mapping.push((out_cid, l_cid, r_cid))
          new_cols.push(Single(name, out_cid, None))
        }
        All(_, tid, tref_id, l_wc_cid) => {
          let out_wc_cid = match
            self.alloc_column(None, SetOp(kind, l_wc_cid, bottom_wc_cid), span) {
            Ok(c) => c
            Err(e) => return Err(e)
          }
          self.wildcard_origins.set(
            out_wc_cid,
            SetOpWildcard(kind, l_wc_cid, bottom_wc_cid),
          )
          mapping.push((out_wc_cid, l_wc_cid, bottom_wc_cid))
          new_cols.push(All(None, tid, tref_id, out_wc_cid))
        }
      }
    }
  }
  if !top_closed && !top_frame.columns.is_empty() {
    let top_cids : Array[Int32] = []
    for fc in top_frame.columns {
      match fc {
        Single(_, c, _) => top_cids.push(c)
        All(_, _, _, c) => top_cids.push(c)
      }
    }
    state.transforms.push(Select(top_cids))
  }
  state.transforms.push(SetOp(kind, bottom_tref, mapping, span))
  let setop_schema_backed = self.frame_has_schema_evidence(top_frame.columns) ||
    self.frame_has_schema_evidence(bottom_frame.columns)
  let setop_origins = self.origins_in_columns(new_cols)
  // Per-slot external catalog evidence is position-mapped and conservative: a
  // set-operation output slot carries catalog evidence only when both branches
  // feeding that slot carry it (wildcard fallback cids carry false).
  let slot_catalog_backed : Map[Int32, Bool] = Map([])
  for m in mapping {
    let (out_cid, l_cid, r_cid) = m
    let cb = self.binding_for_cid(l_cid).catalog_backed &&
      self.binding_for_cid(r_cid).catalog_backed
    slot_catalog_backed.set(out_cid, cb)
  }
  for col in new_cols {
    match col {
      Single(_, cid, _) => {
        let cb = match slot_catalog_backed.get(cid) {
          Some(v) => v
          None => false
        }
        self.set_field_binding(
          cid,
          field_binding_new(UserBinding, setop_schema_backed, cb, setop_origins),
        )
      }
      All(_, _, _, _) => ()
    }
  }
  state.frame = {
    columns: new_cols,
    inputs: top_frame.inputs,
    sort: [],
    partition: [],
    window_frame: None,
  }
  // Set-operation output forms a new relation: old logical instances fully exit.
  state.scope = RelationScope::empty()
  state.sql_sort = []
  state.window_entry_sql_sort = []
  state.reset_window_sort_anchor = true
  if state.in_window {
    state.sort_mutated_in_window = true
  }
  Ok(state)
}

///|
fn find_first_wildcard_cid(frame : Frame) -> Int32 {
  for col in frame.columns {
    match col {
      All(_, _, _, wc_cid) => return wc_cid
      Single(_, _, _) => ()
    }
  }
  if !frame.columns.is_empty() {
    match frame.columns[0] {
      Single(_, cid, _) => cid
      All(_, _, _, wc_cid) => wc_cid
    }
  } else {
    0
  }
}

///|
/// `loop ( step_pipeline )`
/// Lowers into a recursive `TableDecl` with `RelationKind::Loop(initial, self_ref, step)`
/// (`prefer_cte: true`), connects the main pipeline via `From(loop_tref)`, and records
/// `ColumnOrigin::LoopCol(initial_cid, step_cid)` for every output column.
fn Resolver::apply_loop(
  self : Resolver,
  state : PipelineState,
  args : Array[@syntax.Expr],
  named_args : Array[@syntax.NamedArg],
  ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[PipelineState, SemanticError] {
  match reject_named_args("loop", named_args) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  if args.length() != 1 {
    return Err(
      SemanticError::new(
        InvalidArity,
        "`loop` expects 1 argument (recursive step pipeline), got \{args.length()}",
        span,
      ),
    )
  }
  // 1. Obtain `initial` TableRef and its column frame.
  // Per-slot catalog evidence flags are read from the materialized initial_frame
  // bindings (after any pre-loop initial CTE re-instantiation) so they align 1-to-1
  // with `initial_frame` and `export_from_frame(initial_frame)` slots.
  // Reuse `existing_tref` ONLY when the pre-loop pipeline is a bare `From(existing_tref)`
  // whose original column list matches `state.frame.to_select_cids()` 1-to-1; otherwise
  // emit `Select(init_cids)` into a dedicated initial `TableDecl` so preceding `select`/`select !{...}`
  // projections are never silently dropped.
  let pre_select_cids = state.frame.to_select_cids()
  let can_reuse_from : @rq.TableRef? = if state.transforms.length() == 1 {
    match state.transforms[0] {
      From(existing_tref) => {
        let decl_cols = self.tables[existing_tref.source].relation.columns
        if existing_tref.columns.length() == pre_select_cids.length() &&
          decl_cols.length() == pre_select_cids.length() {
          let mut exact_match = true
          for i in 0..<pre_select_cids.length() {
            if existing_tref.columns[i].1 != pre_select_cids[i] {
              exact_match = false
              break
            }
          }
          if exact_match {
            Some(existing_tref)
          } else {
            None
          }
        } else {
          None
        }
      }
      _ => None
    }
  } else {
    None
  }
  let (initial_tref, initial_frame) : (@rq.TableRef, Frame) = match
    can_reuse_from {
    Some(existing_tref) => (existing_tref, state.frame)
    None => {
      // Capture the pre-loop relation export contract before appending `Select`
      // so the synthesized initial CTE preserves field certainty and wildcard
      // resolution facts instead of falling back to `default_relation_export`.
      let init_export = self.export_from_frame(state.frame)
      let init_cols = state.frame.to_relation_columns()
      state.transforms.push(Select(pre_select_cids))
      let init_rel : @rq.Relation = {
        kind: Pipeline(state.transforms),
        columns: init_cols,
        span,
      }
      let init_tid = match self.register_table(None, init_rel, true, span) {
        Ok(t) => t
        Err(e) => return Err(e)
      }
      self.relation_exports.set(init_tid, init_export)
      match self.instantiate_table_ref(init_tid, None, span) {
        Ok((tref, frame, _scope)) => (tref, frame)
        Err(e) => return Err(e)
      }
    }
  }
  // 2. Reserve `loop_tid` so `self_ref.source == loop_tid`.
  let loop_tid = match self.reserve_cte_table(span) {
    Ok(t) => t
    Err(e) => return Err(e)
  }
  // 3. Build recursive self-reference `self_ref` mirroring `initial_frame`.
  let self_ref_id = self.alloc_table_ref_id()
  let self_ref_cols : Array[(@rq.RelationColumn, Int32)] = []
  let step_frame_cols : Array[FrameColumn] = []
  let self_col_cache : Map[String, Int32] = Map([])
  for fc in initial_frame.columns {
    match fc {
      Single(name, _, _) => {
        let cname = match name {
          Some(n) => n
          None => ""
        }
        let scid = match
          self.alloc_column(
            name,
            TableColumn(loop_tid, self_ref_id, cname),
            span,
          ) {
          Ok(c) => c
          Err(e) => return Err(e)
        }
        self_ref_cols.push((Single(name), scid))
        step_frame_cols.push(Single(name, scid, None))
        match name {
          Some(n) => self_col_cache.set(n, scid)
          None => ()
        }
      }
      All(_, _, _, _) => {
        let swc_cid = match
          self.alloc_column(None, TableWildcard(loop_tid, self_ref_id), span) {
          Ok(c) => c
          Err(e) => return Err(e)
        }
        self_ref_cols.push((Wildcard, swc_cid))
        step_frame_cols.push(All(None, loop_tid, self_ref_id, swc_cid))
        self.wildcard_origins.set(swc_cid, Table(loop_tid, self_ref_id))
      }
    }
  }
  self.table_ref_columns.set(self_ref_id, self_ref_cols)
  self.tref_col_cache.set(self_ref_id, self_col_cache)
  let init_catalog_flags : Array[Bool] = []
  for fc in initial_frame.columns {
    init_catalog_flags.push(self.slot_catalog_backed(fc))
  }
  self.bind_recursive_input_columns(
    self.export_from_frame(initial_frame),
    step_frame_cols,
    self_ref_id,
    init_catalog_flags,
  )
  let self_ref : @rq.TableRef = {
    id: self_ref_id,
    source: loop_tid,
    columns: self_ref_cols,
    name: None,
  }
  let (step_scope, _step_qid) = self.create_physical_relation_scope(
    None,
    loop_tid,
    self_ref_id,
    step_frame_cols,
  )
  let init_step_state : PipelineState = {
    transforms: [From(self_ref)],
    frame: {
      columns: step_frame_cols,
      inputs: [
        { alias_name: None, table_id: loop_tid, table_ref_id: self_ref_id, },
      ],
      sort: [],
      partition: [],
      window_frame: None,
    },
    scope: step_scope,
    in_window: false,
    sort_mutated_in_window: false,
    sql_sort: [],
    window_entry_sql_sort: [],
    reset_window_sort_anchor: false,
  }
  // 4. Lower the recursive `step` pipeline and terminate with `Transform::Select`.
  let step_state = match
    self.apply_pipeline_stage(init_step_state, args[0], ctx) {
    Ok(s) => s
    Err(e) => return Err(e)
  }
  let step_select_cids = step_state.frame.to_select_cids()
  step_state.transforms.push(Select(step_select_cids))
  // 5. Verify column compatibility between `initial` and `step`.
  let init_closed = initial_frame.is_closed()
  let step_closed = step_state.frame.is_closed()
  if init_closed &&
    step_closed &&
    initial_frame.columns.length() != step_state.frame.columns.length() {
    return Err(
      SemanticError::new(
        InvalidTransform,
        "`loop` step produces \{step_state.frame.columns.length()} column(s), but initial relation has \{initial_frame.columns.length()}",
        span,
      ),
    )
  }
  // 6. Finalize the recursive `TableDecl` (`prefer_cte: true`).
  let loop_rel_cols = if init_closed {
    initial_frame.to_relation_columns()
  } else if step_closed {
    step_state.frame.to_relation_columns()
  } else {
    initial_frame.to_relation_columns()
  }
  let loop_rel : @rq.Relation = {
    kind: Loop(initial_tref, self_ref, step_state.transforms),
    columns: loop_rel_cols,
    span,
  }
  self.tables[loop_tid] = {
    id: loop_tid,
    name: None,
    relation: loop_rel,
    prefer_cte: true,
  }
  // 7. Create `loop_tref` and allocate `LoopCol(initial_cid, step_cid)` columns.
  let loop_tref_id = self.alloc_table_ref_id()
  let loop_ref_cols : Array[(@rq.RelationColumn, Int32)] = []
  let out_frame_cols : Array[FrameColumn] = []
  let loop_col_cache : Map[String, Int32] = Map([])
  let init_wc_fallback = find_first_wildcard_cid(initial_frame)
  let step_wc_fallback = find_first_wildcard_cid(step_state.frame)
  let loop_pairs : Array[(Int32, Int32, Int32, Bool)] = []
  if init_closed {
    for i in 0..<initial_frame.columns.length() {
      let (i_name, i_cid) = match initial_frame.columns[i] {
        Single(n, c, _) => (n, c)
        All(_, _, _, c) => (None, c)
      }
      let s_cid = if i < step_select_cids.length() {
        step_select_cids[i]
      } else {
        step_wc_fallback
      }
      let out_cid = match
        self.alloc_column(i_name, LoopCol(i_cid, s_cid), span) {
        Ok(c) => c
        Err(e) => return Err(e)
      }
      loop_pairs.push((out_cid, i_cid, s_cid, init_catalog_flags[i]))
      loop_ref_cols.push((Single(i_name), out_cid))
      out_frame_cols.push(Single(i_name, out_cid, None))
      match i_name {
        Some(n) => loop_col_cache.set(n, out_cid)
        None => ()
      }
    }
  } else if step_closed {
    for i in 0..<step_state.frame.columns.length() {
      let (s_name, s_cid) = match step_state.frame.columns[i] {
        Single(n, c, _) => (n, c)
        All(_, _, _, c) => (None, c)
      }
      let i_cid = if i < initial_frame.columns.length() {
        match initial_frame.columns[i] {
          Single(_, c, _) => c
          All(_, _, _, c) => c
        }
      } else {
        init_wc_fallback
      }
      let out_cid = match
        self.alloc_column(s_name, LoopCol(i_cid, s_cid), span) {
        Ok(c) => c
        Err(e) => return Err(e)
      }
      let cflag = if i < init_catalog_flags.length() {
        init_catalog_flags[i]
      } else {
        false
      }
      loop_pairs.push((out_cid, i_cid, s_cid, cflag))
      loop_ref_cols.push((Single(s_name), out_cid))
      out_frame_cols.push(Single(s_name, out_cid, None))
      match s_name {
        Some(n) => loop_col_cache.set(n, out_cid)
        None => ()
      }
    }
  } else {
    for fc in initial_frame.columns {
      match fc {
        Single(name, i_cid, _) => {
          let out_cid = match
            self.alloc_column(name, LoopCol(i_cid, step_wc_fallback), span) {
            Ok(c) => c
            Err(e) => return Err(e)
          }
          loop_pairs.push((out_cid, i_cid, step_wc_fallback, false))
          loop_ref_cols.push((Single(name), out_cid))
          out_frame_cols.push(Single(name, out_cid, None))
          match name {
            Some(n) => loop_col_cache.set(n, out_cid)
            None => ()
          }
        }
        All(_, _, _, i_wc) => {
          let out_wc = match
            self.alloc_column(None, LoopCol(i_wc, step_wc_fallback), span) {
            Ok(c) => c
            Err(e) => return Err(e)
          }
          self.wildcard_origins.set(
            out_wc,
            LoopWildcard(loop_tref_id, i_wc, step_wc_fallback),
          )
          loop_ref_cols.push((Wildcard, out_wc))
          out_frame_cols.push(All(None, loop_tid, loop_tref_id, out_wc))
        }
      }
    }
  }
  self.table_ref_columns.set(loop_tref_id, loop_ref_cols)
  self.tref_col_cache.set(loop_tref_id, loop_col_cache)
  self.bind_loop_output_columns(
    loop_tref_id,
    loop_pairs,
    initial_frame,
    step_state.frame,
    out_frame_cols,
  )
  let loop_tref : @rq.TableRef = {
    id: loop_tref_id,
    source: loop_tid,
    columns: loop_ref_cols,
    name: None,
  }
  let (loop_scope, _loop_qid) = self.create_physical_relation_scope(
    None,
    loop_tid,
    loop_tref_id,
    out_frame_cols,
  )
  Ok({
    transforms: [From(loop_tref)],
    frame: {
      columns: out_frame_cols,
      inputs: [
        { alias_name: None, table_id: loop_tid, table_ref_id: loop_tref_id, },
      ],
      sort: [],
      partition: [],
      window_frame: None,
    },
    scope: loop_scope,
    in_window: false,
    sort_mutated_in_window: false,
    sql_sort: [],
    window_entry_sql_sort: [],
    reset_window_sort_anchor: false,
  })
}
