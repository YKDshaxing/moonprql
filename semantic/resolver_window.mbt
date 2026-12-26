///|
/// Resolve partition key expressions (used by `group` and `window partition:...`),
/// materializing complex or explicitly assigned keys as `Compute` without mutating `Frame.columns`.
fn Resolver::resolve_partition_keys(
  self : Resolver,
  arg : @syntax.Expr,
  frame : Frame,
  scope : RelationScope,
  transforms : Array[@rq.Transform],
  ctx : EvalCtx,
) -> Result[Array[Int32], SemanticError] {
  let items = match self.extract_items_with_ctx(arg, ctx) {
    Ok(it) => it
    Err(e) => return Err(e)
  }
  if items.is_empty() {
    return Err(
      SemanticError::new(
        InvalidArgument,
        "partition keys cannot be empty",
        arg.span,
      ),
    )
  }
  let cids : Array[Int32] = []
  let seen_cids : Map[Int32, Bool] = Map([])
  let seen_names : Map[String, Bool] = Map([])
  for pair in items {
    let (item_u, item_ctx) = pair
    let (key_name, rhs) : (String?, @syntax.Expr) = match item_u.kind {
      Assign(name, val) => (Some(name), val)
      _ => (None, item_u)
    }
    match key_name {
      Some(n) => {
        if seen_names.contains(n) {
          return Err(
            SemanticError::new(
              DuplicateColumn,
              "duplicate partition/group key `\{n}`",
              item_u.span,
            ),
          )
        }
        seen_names.set(n, true)
      }
      None => ()
    }
    let lowered = match
      self.lower_expr(
        rhs,
        frame,
        scope,
        transforms,
        Row(false, false),
        item_ctx,
      ) {
      Ok(l) => l
      Err(e) => return Err(e)
    }
    let cid = match (key_name, lowered.expr.kind) {
      (None, ColumnRef(existing_cid)) => existing_cid
      _ => {
        let new_cid = match
          self.alloc_column(
            key_name,
            Computed(lowered.expr, Derived),
            item_u.span,
          ) {
          Ok(c) => c
          Err(e) => return Err(e)
        }
        transforms.push(
          Compute({
            id: new_cid,
            expr: lowered.expr,
            window: None,
            is_aggregation: false,
            name: key_name,
            span: item_u.span,
          }),
        )
        new_cid
      }
    }
    if seen_cids.contains(cid) {
      return Err(
        SemanticError::new(
          DuplicateColumn,
          "duplicate partition/group key column",
          item_u.span,
        ),
      )
    }
    seen_cids.set(cid, true)
    cids.push(cid)
  }
  Ok(cids)
}

///|
/// `group { keys } ( pipeline )`
fn Resolver::apply_group(
  self : Resolver,
  state : PipelineState,
  args : Array[@syntax.Expr],
  named_args : Array[@syntax.NamedArg],
  ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[PipelineState, SemanticError] {
  match reject_named_args("group", named_args) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  if args.length() != 2 {
    return Err(
      SemanticError::new(
        InvalidArity,
        "`group` expects 2 arguments (`keys` and inner pipeline), got \{args.length()}",
        span,
      ),
    )
  }
  let group_cids = match
    self.resolve_partition_keys(
      args[0],
      state.frame,
      state.scope,
      state.transforms,
      ctx,
    ) {
    Ok(c) => c
    Err(e) => return Err(e)
  }
  let prev_partition = state.frame.partition.copy()
  let prev_sort = state.frame.sort.copy()
  let prev_window_frame = state.frame.window_frame
  let input_frame = state.frame.clone()
  // Match `prqlc 0.13.14`: entering `group` outside an enclosing `window` clears
  // any pending outer `Sort` immediately (sealing a preceding `ORDER BY ... LIMIT`
  // inside a CTE if needed) so neither inner transforms nor post-group stages
  // inherit or project stale outer sort keys.
  if prev_partition.is_empty() &&
    !state.in_window &&
    (!state.sql_sort.is_empty() || !prev_sort.is_empty()) {
    state.transforms.push(Sort([]))
    state.sql_sort = []
  }
  state.frame.partition = group_cids
  state.frame.sort = []
  let next_state = match self.apply_pipeline_stage(state, args[1], ctx) {
    Ok(s) => s
    Err(e) => return Err(e)
  }
  let did_aggregate = next_state.frame.partition != group_cids
  next_state.frame.partition = prev_partition
  if !did_aggregate {
    // Match `prqlc 0.13.14`: exiting `group` clears the logical window sort context.
    // Inside `window`, restore the enclosing window's entry physical SQL sort if an
    // earlier `sort` inside the same `window` overrode it (sealing any consumed
    // `sort | take` into a CTE while keeping the outer `ORDER BY` aligned with `prqlc`).
    next_state.frame.sort = []
    next_state.frame.window_frame = prev_window_frame
    self.restore_group_keys(next_state.frame, input_frame, group_cids)
    if prev_partition.is_empty() &&
      next_state.in_window &&
      next_state.sql_sort != next_state.window_entry_sql_sort {
      let restore_sort = next_state.window_entry_sql_sort.copy()
      next_state.transforms.push(Sort(restore_sort))
      next_state.sql_sort = restore_sort
    }
  }
  if next_state.in_window {
    next_state.sort_mutated_in_window = true
  }
  next_state.scope = self.reconcile_scope(next_state.frame, next_state.scope)
  Ok(next_state)
}

///|
/// On exit from a non-aggregating `group`, match `prqlc` 0.13.14: the group
/// keys lead the output relation and always keep their original values, so an
/// inner `select` that drops a key cannot remove it and an inner `derive` that
/// reuses a key name cannot replace it. When an open wildcard already
/// projects the key, keep the inner column in the output and bind explicit
/// references to the original key.
fn Resolver::restore_group_keys(
  self : Resolver,
  frame : Frame,
  input_frame : Frame,
  group_cids : Array[Int32],
) -> Unit {
  let key_cols : Array[FrameColumn] = []
  let key_names : Array[(String, String?, Int32, Bool)] = []
  for cid in group_cids {
    let mut entry : FrameColumn? = None
    for col in input_frame.columns {
      match col {
        Single(_, c, _) if c == cid => {
          entry = Some(col)
          break
        }
        _ => ()
      }
    }
    let (name, alias_name, explicit) = match entry {
      Some(Single(n, _, a)) => (n, a, true)
      _ => {
        let meta_name = if cid >= 0 && cid < self.columns.length() {
          self.columns[cid].name
        } else {
          None
        }
        let mut alias_name : String? = None
        if cid >= 0 && cid < self.columns.length() {
          match self.columns[cid].origin {
            TableColumn(_, tref, _) =>
              for input in input_frame.inputs {
                if input.table_ref_id == tref {
                  alias_name = input.alias_name
                  break
                }
              }
            _ => ()
          }
        }
        (meta_name, alias_name, false)
      }
    }
    let covered_by_wildcard = !explicit &&
      name is Some(n) &&
      frame.columns
      .iter()
      .any(fn(col) {
        match col {
          All(_, _, tref, wc_cid) =>
            self.lookup_materialized_wildcard_column(tref, wc_cid, n) ==
            Some(cid)
          Single(_, _, _) => false
        }
      })
    match name {
      Some(n) => key_names.push((n, alias_name, cid, covered_by_wildcard))
      None => ()
    }
    if !covered_by_wildcard {
      key_cols.push(Single(name, cid, alias_name))
    }
  }
  let rest : Array[FrameColumn] = []
  for col in frame.columns {
    match col {
      Single(n, cid, a) => {
        if group_cids.contains(cid) {
          continue
        }
        let mut keep = true
        for key in key_names {
          let (key_name, key_alias, key_cid, covered_by_wildcard) = key
          if n == Some(key_name) && (a is None || a == key_alias) {
            if covered_by_wildcard {
              self.open_group_keys.set(cid, key_cid)
            } else {
              keep = false
            }
            break
          }
        }
        if keep {
          rest.push(col)
        }
      }
      All(_, _, _, _) => rest.push(col)
    }
  }
  frame.columns.clear()
  for col in key_cols {
    frame.columns.push(col)
  }
  for col in rest {
    frame.columns.push(col)
  }
}

///|
/// `aggregate { agg1 = sum x, ... }`
/// Fixed output column order: group keys first, followed by aggregate columns.
/// Forbids non-aggregated bare columns (`NonAggregatedColumn`) and nested
/// aggregations (`NestedAggregation`); permits group keys, `s"..."`, and arithmetic
/// combining aggregations (e.g. `sum a / sum b`).
fn Resolver::apply_aggregate(
  self : Resolver,
  state : PipelineState,
  args : Array[@syntax.Expr],
  named_args : Array[@syntax.NamedArg],
  ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[PipelineState, SemanticError] {
  match reject_named_args("aggregate", named_args) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  if args.length() != 1 {
    return Err(
      SemanticError::new(
        InvalidArity,
        "`aggregate` expects 1 argument, got \{args.length()}",
        span,
      ),
    )
  }
  let items = match self.extract_items_with_ctx(args[0], ctx) {
    Ok(it) => it
    Err(e) => return Err(e)
  }
  if items.is_empty() {
    return Err(
      SemanticError::new(
        InvalidArgument,
        "`aggregate` requires at least one aggregation expression",
        args[0].span,
      ),
    )
  }
  let partition_cids = state.frame.partition.copy()
  let out_cols : Array[FrameColumn] = []
  let group_key_names : Map[String, Bool] = Map([])
  for pcid in partition_cids {
    let (frame_name, frame_alias) = state.frame.lookup_cid_info(pcid)
    let col_name = match frame_name {
      Some(n) => Some(n)
      None => self.columns[pcid].name
    }
    match col_name {
      Some(n) => {
        if group_key_names.contains(n) {
          return Err(
            SemanticError::new(
              DuplicateColumn,
              "duplicate group key column name `\{n}` in `aggregate`",
              span,
            ),
          )
        }
        group_key_names.set(n, true)
      }
      None => ()
    }
    out_cols.push(Single(col_name, pcid, frame_alias))
  }
  let agg_start_idx = out_cols.length()
  let local_agg_computes : Map[Int32, Int32] = Map([])
  let agg_cids : Array[Int32] = []
  for pair in items {
    let (item_u, item_ctx) = pair
    let (col_name, rhs) : (String?, @syntax.Expr) = match item_u.kind {
      Assign(name, val) => (Some(name), val)
      _ => (None, item_u)
    }
    match col_name {
      Some(n) => {
        if group_key_names.contains(n) {
          return Err(
            SemanticError::new(
              DuplicateColumn,
              "duplicate column name `\{n}` in `aggregate`",
              item_u.span,
            ),
          )
        }
        // Demote any earlier aggregate item with the same alias to anonymous (`None`),
        // or reject immediately when `strict_duplicate_aliases` is enabled.
        for i in agg_start_idx..<out_cols.length() {
          match out_cols[i] {
            Single(Some(prev_n), prev_cid, _) if prev_n == n => {
              if self.policy.strict_duplicate_aliases {
                return Err(
                  SemanticError::new(
                    DuplicateColumn,
                    "duplicate column name `\{n}` in `aggregate`",
                    item_u.span,
                  ),
                )
              }
              match local_agg_computes.get(prev_cid) {
                Some(tr_idx) =>
                  match state.transforms[tr_idx] {
                    Compute(c) =>
                      state.transforms[tr_idx] = Compute({ ..c, name: None, })
                    _ => ()
                  }
                None => ()
              }
              let prev_meta = self.columns[prev_cid]
              self.columns[prev_cid] = { ..prev_meta, name: None, }
              out_cols[i] = Single(None, prev_cid, None)
            }
            _ => ()
          }
        }
      }
      None => ()
    }
    let lowered = match
      self.lower_expr(
        rhs,
        state.frame,
        state.scope,
        state.transforms,
        Aggregate(partition_cids),
        item_ctx,
      ) {
      Ok(l) => l
      Err(e) => return Err(e)
    }
    let cid = match
      self.alloc_column(
        col_name,
        Computed(lowered.expr, Aggregated),
        item_u.span,
      ) {
      Ok(c) => c
      Err(e) => return Err(e)
    }
    let tr_idx = state.transforms.length()
    state.transforms.push(
      Compute({
        id: cid,
        expr: lowered.expr,
        window: None,
        is_aggregation: true,
        name: col_name,
        span: item_u.span,
      }),
    )
    self.set_field_binding(
      cid,
      self.user_binding_for_frame(state.frame.columns),
    )
    local_agg_computes.set(cid, tr_idx)
    agg_cids.push(cid)
    out_cols.push(Single(col_name, cid, None))
  }
  state.transforms.push(Aggregate(partition_cids, agg_cids))
  state.frame = {
    columns: out_cols,
    inputs: state.frame.inputs,
    sort: [],
    partition: [],
    window_frame: None,
  }
  // Aggregation forms a new relation: all old logical instances fully exit.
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
/// `window rows:... range:... expanding:true rolling:N partition:... sort:... ( pipeline )`
fn Resolver::apply_window(
  self : Resolver,
  state : PipelineState,
  args : Array[@syntax.Expr],
  named_args : Array[@syntax.NamedArg],
  ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[PipelineState, SemanticError] {
  if args.length() != 1 {
    return Err(
      SemanticError::new(
        InvalidArity,
        "`window` expects 1 positional argument (inner pipeline), got \{args.length()}",
        span,
      ),
    )
  }
  let seen : Map[String, Bool] = Map([])
  let mut rows_arg : @syntax.Expr? = None
  let mut range_arg : @syntax.Expr? = None
  let mut expanding_arg : @syntax.Expr? = None
  let mut rolling_arg : @syntax.Expr? = None
  let mut partition_arg : @syntax.Expr? = None
  let mut sort_arg : @syntax.Expr? = None
  for na in named_args {
    if seen.contains(na.name) {
      return Err(
        SemanticError::new(
          DuplicateNamedArg,
          "duplicate named argument `\{na.name}` in `window`",
          na.span,
        ),
      )
    }
    seen.set(na.name, true)
    match na.name {
      "rows" => rows_arg = Some(na.value)
      "range" => range_arg = Some(na.value)
      "expanding" => expanding_arg = Some(na.value)
      "rolling" => rolling_arg = Some(na.value)
      "partition" => partition_arg = Some(na.value)
      "sort" => sort_arg = Some(na.value)
      other =>
        return Err(
          SemanticError::new(
            UnknownNamedArg,
            "unknown named argument `\{other}` in `window`",
            na.span,
            hint="valid `window` options are `rows`, `range`, `expanding`, `rolling`, `partition`, `sort`",
          ),
        )
    }
  }
  let mut frame_spec_count : Int32 = 0
  if rows_arg is Some(_) {
    frame_spec_count += 1
  }
  if range_arg is Some(_) {
    frame_spec_count += 1
  }
  if expanding_arg is Some(_) {
    frame_spec_count += 1
  }
  if rolling_arg is Some(_) {
    frame_spec_count += 1
  }
  if frame_spec_count > 1 {
    return Err(
      SemanticError::new(
        InvalidWindowSpec,
        "`rows`, `range`, `expanding`, and `rolling` are mutually exclusive in `window`",
        span,
      ),
    )
  }
  let dummy : Array[@rq.Transform] = []
  let new_window_frame : @rq.WindowFrame? = match rows_arg {
    Some(r_expr) =>
      match self.parse_window_range_spec(Rows, r_expr, ctx) {
        Ok(wf) => Some(wf)
        Err(e) => return Err(e)
      }
    None =>
      match range_arg {
        Some(rg_expr) =>
          match self.parse_window_range_spec(Range, rg_expr, ctx) {
            Ok(wf) => Some(wf)
            Err(e) => return Err(e)
          }
        None =>
          match expanding_arg {
            Some(exp_expr) => {
              let lowered = match
                self.lower_expr(
                  exp_expr,
                  Frame::empty(),
                  RelationScope::empty(),
                  dummy,
                  PureScalar,
                  ctx,
                ) {
                Ok(l) => l
                Err(e) => return Err(e)
              }
              match lowered.expr.kind {
                Literal(Bool(true)) =>
                  Some({
                    kind: Rows,
                    start: None,
                    end: Some(make_signed_int_expr(0, exp_expr.span)),
                  })
                Literal(Bool(false)) => None
                _ =>
                  return Err(
                    SemanticError::new(
                      InvalidWindowSpec,
                      "`expanding` in `window` expects a boolean literal (`true` or `false`)",
                      exp_expr.span,
                    ),
                  )
              }
            }
            None =>
              match rolling_arg {
                Some(roll_expr) => {
                  let lowered = match
                    self.lower_expr(
                      roll_expr,
                      Frame::empty(),
                      RelationScope::empty(),
                      dummy,
                      PureScalar,
                      ctx,
                    ) {
                    Ok(l) => l
                    Err(e) => return Err(e)
                  }
                  match @rq.eval_const_int64(lowered.expr) {
                    Some(n) if n >= 1 =>
                      Some({
                        kind: Rows,
                        start: Some(
                          make_signed_int_expr(-(n - 1), roll_expr.span),
                        ),
                        end: Some(make_signed_int_expr(0, roll_expr.span)),
                      })
                    _ =>
                      return Err(
                        SemanticError::new(
                          InvalidWindowSpec,
                          "`rolling` in `window` expects an integer >= 1",
                          roll_expr.span,
                        ),
                      )
                  }
                }
                None => state.frame.window_frame
              }
          }
      }
  }
  let prev_partition = state.frame.partition.copy()
  let prev_sort = state.frame.sort.copy()
  let prev_window_frame = state.frame.window_frame
  let prev_in_window = state.in_window
  let prev_sort_mutated = state.sort_mutated_in_window
  let prev_window_entry_sql_sort = state.window_entry_sql_sort.copy()
  let prev_reset_anchor = state.reset_window_sort_anchor
  match partition_arg {
    Some(p_expr) => {
      let part_cids = match
        self.resolve_partition_keys(
          p_expr,
          state.frame,
          state.scope,
          state.transforms,
          ctx,
        ) {
        Ok(c) => c
        Err(e) => return Err(e)
      }
      state.frame.partition = part_cids
    }
    None => ()
  }
  match sort_arg {
    Some(s_expr) => {
      let sort_keys = match
        self.resolve_sort_keys(
          s_expr,
          state.frame,
          state.scope,
          state.transforms,
          ctx,
        ) {
        Ok(s) => s
        Err(e) => return Err(e)
      }
      state.frame.sort = sort_keys
    }
    None => ()
  }
  state.frame.window_frame = new_window_frame
  state.in_window = true
  state.sort_mutated_in_window = false
  state.window_entry_sql_sort = state.sql_sort.copy()
  state.reset_window_sort_anchor = false
  let next_state = match self.apply_pipeline_stage(state, args[0], ctx) {
    Ok(s) => s
    Err(e) => return Err(e)
  }
  let inner_mutated_sort = next_state.sort_mutated_in_window
  let inner_reset_anchor = next_state.reset_window_sort_anchor
  next_state.frame.partition = prev_partition
  if !inner_mutated_sort {
    next_state.frame.sort = prev_sort
  }
  next_state.frame.window_frame = prev_window_frame
  next_state.in_window = prev_in_window
  next_state.sort_mutated_in_window = prev_sort_mutated || inner_mutated_sort
  if inner_reset_anchor {
    next_state.window_entry_sql_sort = []
    next_state.reset_window_sort_anchor = true
  } else {
    next_state.window_entry_sql_sort = prev_window_entry_sql_sort
    next_state.reset_window_sort_anchor = prev_reset_anchor
  }
  Ok(next_state)
}

///|
fn Resolver::parse_window_range_spec(
  self : Resolver,
  kind : @rq.WindowKind,
  expr : @syntax.Expr,
  ctx : EvalCtx,
) -> Result[@rq.WindowFrame, SemanticError] {
  let dummy : Array[@rq.Transform] = []
  let lowered = match
    self.lower_expr(
      expr,
      Frame::empty(),
      RelationScope::empty(),
      dummy,
      PureScalar,
      ctx,
    ) {
    Ok(l) => l
    Err(e) => return Err(e)
  }
  match lowered.expr.kind {
    Range(start_opt, end_opt) => {
      let s_val = match start_opt {
        Some(s) => @rq.eval_const_int64(s)
        None => None
      }
      let e_val = match end_opt {
        Some(e) => @rq.eval_const_int64(e)
        None => None
      }
      match (s_val, e_val) {
        (Some(sv), Some(ev)) if sv > ev =>
          return Err(
            SemanticError::new(
              InvalidWindowSpec,
              "invalid window frame range: start (\{sv}) must be <= end (\{ev})",
              expr.span,
            ),
          )
        _ => ()
      }
      Ok({ kind, start: start_opt, end: end_opt, })
    }
    _ =>
      Err(
        SemanticError::new(
          InvalidWindowSpec,
          "window frame bound must be a range such as `-2..0`, `..0`, `0..`, or `..`",
          expr.span,
        ),
      )
  }
}

///|
/// Enforce the atomic window `Compute` invariant:
/// - Non-frameable functions (`lag`/`lead`/`rank`/`rank_dense`/`row_number`) force `frame: None`.
/// - At top level of a `Compute` RHS, return `atomic_window: Some(w)` directly.
/// - Inside any compound expression (e.g. `salary - lag 1 salary`, `sum (lag 1 x)`),
///   hoist into an anonymous atomic `Compute(window: Some(w))` and return `ColumnRef(cid)`.
fn Resolver::emit_or_return_atomic_window(
  self : Resolver,
  spec : BuiltinSpec,
  lowered_args : Array[@rq.Expr],
  frame : Frame,
  transforms : Array[@rq.Transform],
  top_level_atomic_ok : Bool,
  span : @syntax.Span,
) -> Result[LoweredExpr, SemanticError] {
  let apply_frame = match spec.canonical {
    "std.first" | "std.last" => self.policy.first_last_explicit_frames
    _ => spec.frameable
  }
  let win_frame : @rq.WindowFrame? = if apply_frame {
    frame.window_frame
  } else {
    None
  }
  let win : @rq.Window = {
    frame: win_frame,
    partition: frame.partition.copy(),
    sort: frame.sort.copy(),
  }
  let call_expr : @rq.Expr = {
    kind: BuiltinCall(spec.canonical, lowered_args),
    span,
  }
  if top_level_atomic_ok {
    return Ok({ expr: call_expr, atomic_window: Some(win), })
  }
  let cid = match self.alloc_column(None, Computed(call_expr, Windowed), span) {
    Ok(c) => c
    Err(e) => return Err(e)
  }
  transforms.push(
    Compute({
      id: cid,
      expr: call_expr,
      window: Some(win),
      is_aggregation: false,
      name: None,
      span,
    }),
  )
  Ok({ expr: { kind: ColumnRef(cid), span, }, atomic_window: None, })
}
