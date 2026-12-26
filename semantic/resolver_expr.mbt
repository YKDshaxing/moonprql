///|
/// Return the child lowering mode (disabling `top_level_atomic_ok` so nested
/// window/aggregate calls hoist into anonymous atomic `Compute` transforms).
fn child_mode(mode : ExprMode) -> ExprMode {
  match mode {
    Row(allow_win, _) => Row(allow_win, false)
    other => other
  }
}

///|
/// Core expression lowering routine covering all `@syntax.ExprKind` variants,
/// `Paren` stripping, `std.*` & `as` casts, `Binary(RegexSearch|In)` normalization,
/// `Case` trailing `true` lowering, scalar pipelines, `BoundExpr` macro expansion,
/// and atomic window `Compute` splitting.
fn Resolver::lower_expr(
  self : Resolver,
  expr : @syntax.Expr,
  frame : Frame,
  scope : RelationScope,
  transforms : Array[@rq.Transform],
  mode : ExprMode,
  ctx : EvalCtx,
) -> Result[LoweredExpr, SemanticError] {
  let unwrapped = strip_parens(expr)
  let span = unwrapped.span
  let counts_depth = match unwrapped.kind {
    Literal(_) | Param(_) | Ident(_) => false
    _ => true
  }
  if counts_depth {
    match self.enter_eval_depth(span) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
  }
  let res = self.lower_expr_inner(
    unwrapped, frame, scope, transforms, mode, ctx, span,
  )
  if counts_depth {
    self.leave_eval_depth()
  }
  res
}

///|
fn Resolver::lower_expr_inner(
  self : Resolver,
  unwrapped : @syntax.Expr,
  frame : Frame,
  scope : RelationScope,
  transforms : Array[@rq.Transform],
  mode : ExprMode,
  ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[LoweredExpr, SemanticError] {
  match unwrapped.kind {
    Literal(lit) =>
      Ok({ expr: { kind: Literal(lit), span, }, atomic_window: None, })
    Param(p) => Ok({ expr: { kind: Param(p), span, }, atomic_window: None, })
    Ident(parts) =>
      self.lower_ident(parts, frame, scope, transforms, mode, ctx, span)
    Unary(op, inner) =>
      match op {
        EqSelf =>
          match mode {
            Join(left, right) =>
              self.lower_join_self_eq(inner, left, right, ctx, span)
            _ =>
              Err(
                SemanticError::new(
                  InvalidJoinSelfEq,
                  "`==col` self-equality shorthand is only valid inside a `join` condition",
                  span,
                ),
              )
          }
        Neg => {
          let sub = match
            self.lower_expr(
              inner,
              frame,
              scope,
              transforms,
              child_mode(mode),
              ctx,
            ) {
            Ok(l) => l
            Err(e) => return Err(e)
          }
          Ok({
            expr: { kind: Unary(Neg, sub.expr), span, },
            atomic_window: None,
          })
        }
        Pos => {
          let sub = match
            self.lower_expr(
              inner,
              frame,
              scope,
              transforms,
              child_mode(mode),
              ctx,
            ) {
            Ok(l) => l
            Err(e) => return Err(e)
          }
          Ok({
            expr: { kind: Unary(Pos, sub.expr), span, },
            atomic_window: None,
          })
        }
        Not => {
          let sub = match
            self.lower_expr(
              inner,
              frame,
              scope,
              transforms,
              child_mode(mode),
              ctx,
            ) {
            Ok(l) => l
            Err(e) => return Err(e)
          }
          Ok({
            expr: { kind: Unary(Not, sub.expr), span, },
            atomic_window: None,
          })
        }
      }
    Binary(op, lhs, rhs) => {
      let c_mode = child_mode(mode)
      match op {
        RegexSearch => {
          let l = match
            self.lower_expr(lhs, frame, scope, transforms, c_mode, ctx) {
            Ok(v) => v.expr
            Err(e) => return Err(e)
          }
          let r = match
            self.lower_expr(rhs, frame, scope, transforms, c_mode, ctx) {
            Ok(v) => v.expr
            Err(e) => return Err(e)
          }
          Ok({
            expr: { kind: BuiltinCall("std.regex", [l, r]), span, },
            atomic_window: None,
          })
        }
        In => {
          // Canonical RQ argument order for `std.in` is `[value, container]` so that
          // `x in 1..10` and `x | in 1..10` produce identical `BuiltinCall("std.in", [x, Range(1, 10)])`.
          let val = match
            self.lower_expr(lhs, frame, scope, transforms, c_mode, ctx) {
            Ok(v) => v.expr
            Err(e) => return Err(e)
          }
          let container = match
            self.lower_in_container(rhs, frame, scope, transforms, c_mode, ctx) {
            Ok(c) => c
            Err(e) => return Err(e)
          }
          Ok({
            expr: { kind: BuiltinCall("std.in", [val, container]), span, },
            atomic_window: None,
          })
        }
        _ => {
          let l = match
            self.lower_expr(lhs, frame, scope, transforms, c_mode, ctx) {
            Ok(v) => v.expr
            Err(e) => return Err(e)
          }
          let r = match
            self.lower_expr(rhs, frame, scope, transforms, c_mode, ctx) {
            Ok(v) => v.expr
            Err(e) => return Err(e)
          }
          Ok({ expr: { kind: Binary(op, l, r), span, }, atomic_window: None, })
        }
      }
    }
    Range(start_opt, end_opt) => {
      let c_mode = child_mode(mode)
      let s = match start_opt {
        Some(se) =>
          match self.lower_expr(se, frame, scope, transforms, c_mode, ctx) {
            Ok(v) => Some(v.expr)
            Err(e) => return Err(e)
          }
        None => None
      }
      let e = match end_opt {
        Some(ee) =>
          match self.lower_expr(ee, frame, scope, transforms, c_mode, ctx) {
            Ok(v) => Some(v.expr)
            Err(e) => return Err(e)
          }
        None => None
      }
      Ok({ expr: { kind: Range(s, e), span, }, atomic_window: None, })
    }
    Array(items) => {
      let c_mode = child_mode(mode)
      let out : Array[@rq.Expr] = []
      for item in items {
        let lowered = match
          self.lower_expr(item, frame, scope, transforms, c_mode, ctx) {
          Ok(v) => v.expr
          Err(e) => return Err(e)
        }
        out.push(lowered)
      }
      Ok({ expr: { kind: Array(out), span, }, atomic_window: None, })
    }
    FString(items) => {
      let parts = match
        self.lower_interp_items(
          items,
          frame,
          scope,
          transforms,
          child_mode(mode),
          ctx,
          false,
        ) {
        Ok(p) => p
        Err(e) => return Err(e)
      }
      Ok({ expr: { kind: FString(parts), span, }, atomic_window: None, })
    }
    SString(items) => {
      let parts = match
        self.lower_interp_items(
          items,
          frame,
          scope,
          transforms,
          child_mode(mode),
          ctx,
          true,
        ) {
        Ok(p) => p
        Err(e) => return Err(e)
      }
      Ok({ expr: { kind: SString(parts), span, }, atomic_window: None, })
    }
    Case(branches) => {
      let c_mode = child_mode(mode)
      let n = branches.length()
      let has_else = if n > 0 {
        match strip_parens(branches[n - 1].condition).kind {
          Literal(Bool(true)) => true
          _ => false
        }
      } else {
        false
      }
      let limit = if has_else { n - 1 } else { n }
      let lowered_branches : Array[(@rq.Expr, @rq.Expr)] = []
      for i in 0..<limit {
        let b = branches[i]
        let cond = match
          self.lower_expr(b.condition, frame, scope, transforms, c_mode, ctx) {
          Ok(v) => v.expr
          Err(e) => return Err(e)
        }
        let val = match
          self.lower_expr(b.value, frame, scope, transforms, c_mode, ctx) {
          Ok(v) => v.expr
          Err(e) => return Err(e)
        }
        lowered_branches.push((cond, val))
      }
      let otherwise : @rq.Expr? = if has_else {
        match
          self.lower_expr(
            branches[n - 1].value,
            frame,
            scope,
            transforms,
            c_mode,
            ctx,
          ) {
          Ok(v) => Some(v.expr)
          Err(e) => return Err(e)
        }
      } else {
        None
      }
      Ok({
        expr: { kind: Case(lowered_branches, otherwise), span, },
        atomic_window: None,
      })
    }
    FuncCall(callee, args, named_args) => {
      let bound_args : Array[BoundExpr] = []
      for a in args {
        bound_args.push({
          expr: a,
          env: ctx.env,
          active_calls: ctx.active_calls,
          active_vars: ctx.active_vars,
        })
      }
      self.lower_call(
        callee, bound_args, named_args, frame, scope, transforms, mode, ctx, span,
      )
    }
    Pipeline(stages) =>
      self.lower_scalar_pipeline(
        stages, frame, scope, transforms, mode, ctx, span,
      )
    Tuple(_) =>
      Err(
        SemanticError::new(
          InvalidArgument,
          "tuple `{...}` cannot be used as a scalar expression",
          span,
        ),
      )
    Assign(_, _) =>
      Err(
        SemanticError::new(
          InvalidArgument,
          "assignment `=` is not allowed inside a scalar expression",
          span,
        ),
      )
    Func(_, _, _, _) =>
      Err(
        SemanticError::new(
          InvalidArgument,
          "unapplied function value cannot be used as a scalar expression",
          span,
        ),
      )
    Paren(_) =>
      // Unreachable after `strip_parens`, kept for exhaustiveness.
      Err(
        SemanticError::new(
          InvalidArgument,
          "unexpected parenthesized expression",
          span,
        ),
      )
  }
}

///|
fn Resolver::lower_interp_items(
  self : Resolver,
  items : Array[@syntax.InterpolateItem],
  frame : Frame,
  scope : RelationScope,
  transforms : Array[@rq.Transform],
  mode : ExprMode,
  ctx : EvalCtx,
  is_sstring : Bool,
) -> Result[Array[@rq.InterpolatePart], SemanticError] {
  // Inside `s"..."` within `aggregate`, allow direct column references (e.g. `s"COUNT(DISTINCT {user_id})"`).
  let item_mode = match (is_sstring, mode) {
    (true, Aggregate(_)) => InsideAggregate
    _ => mode
  }
  let out : Array[@rq.InterpolatePart] = []
  for item in items {
    match item {
      Literal(s) => out.push(Literal(s))
      Expr(e, fmt) => {
        let lowered = match
          self.lower_expr(e, frame, scope, transforms, item_mode, ctx) {
          Ok(v) => v.expr
          Err(err) => return Err(err)
        }
        out.push(Expr(lowered, fmt))
      }
    }
  }
  Ok(out)
}

///|
/// Expand `==col` inside a `join` condition into `this.col == that.col`.
fn Resolver::lower_join_self_eq(
  self : Resolver,
  inner : @syntax.Expr,
  left : JoinSide,
  right : JoinSide,
  ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[LoweredExpr, SemanticError] {
  let inner_u = strip_parens(inner)
  let col_name : String = match inner_u.kind {
    Ident([name]) if name != "*" =>
      // If `name` is a function parameter thunk pointing to a column ident, unwrap it.
      match ctx.env.lookup([name]) {
        Some(Param(bound)) =>
          match strip_parens(bound.expr).kind {
            Ident([n]) if n != "*" => n
            _ =>
              return Err(
                SemanticError::new(
                  InvalidJoinSelfEq,
                  "`==` shorthand requires a simple column name",
                  inner.span,
                ),
              )
          }
        _ => name
      }
    _ =>
      return Err(
        SemanticError::new(
          InvalidJoinSelfEq,
          "`==` shorthand requires a simple column name such as `==dept_id`",
          inner.span,
        ),
      )
  }
  let left_cid = match
    self.resolve_frame_lookup(
      self.lookup_unqualified_frame(left.frame, col_name),
      col_name,
      span,
    ) {
    Ok(c) => c
    Err(e) => return Err(e)
  }
  let right_cid = match
    self.resolve_frame_lookup(
      self.lookup_unqualified_frame(right.frame, col_name),
      col_name,
      span,
    ) {
    Ok(c) => c
    Err(e) => return Err(e)
  }
  Ok({
    expr: {
      kind: Binary(Eq, { kind: ColumnRef(left_cid), span, }, {
        kind: ColumnRef(right_cid),
        span,
      }),
      span,
    },
    atomic_window: None,
  })
}

///|
fn Resolver::resolve_frame_lookup(
  self : Resolver,
  lookup : FrameLookup,
  display_name : String,
  span : @syntax.Span,
) -> Result[Int32, SemanticError] {
  match lookup {
    FoundSingle(cid, _, _) => Ok(self.open_group_keys.get(cid).unwrap_or(cid))
    FoundWildcard(tid, tref_id, wc_cid, _) => {
      // Extract bare column name from possibly qualified `display_name`.
      let col_only = last_segment(display_name)
      match
        self.materialize_wildcard_column(tid, tref_id, wc_cid, col_only, span) {
        Ok(cid) => {
          if self.derive_stage is Some(stage) {
            stage.wildcard_refs.set(cid, true)
          }
          Ok(cid)
        }
        Err(e) => Err(e)
      }
    }
    Ambiguous(msg) => Err(SemanticError::new(AmbiguousColumn, msg, span))
    NotFound =>
      Err(
        SemanticError::new(
          UndefinedIdent,
          "undefined column or identifier `\{display_name}`",
          span,
        ),
      )
  }
}

///|
fn last_segment(qualified : String) -> String {
  let chars : Array[Char] = []
  for ch in qualified {
    chars.push(ch)
  }
  let mut dot_idx : Int32 = -1
  for i in 0..<chars.length() {
    if chars[i] == '.' {
      dot_idx = i
    }
  }
  if dot_idx < 0 {
    return qualified
  }
  let sb = StringBuilder()
  for i in (dot_idx + 1)..<chars.length() {
    sb.write_char(chars[i])
  }
  sb.to_string()
}

///|
fn Resolver::check_aggregate_column(
  self : Resolver,
  cid : Int32,
  mode : ExprMode,
  display_name : String,
  span : @syntax.Span,
) -> Result[Unit, SemanticError] {
  let _ = self
  match mode {
    Aggregate(partition_cids) =>
      if !partition_cids.contains(cid) {
        return Err(
          SemanticError::new(
            NonAggregatedColumn,
            "column `\{display_name}` must be aggregated or listed in `group`",
            span,
            hint="wrap `\{display_name}` in an aggregate function such as `sum`, `average`, `min`, `max`, or add it to `group`",
          ),
        )
      }
    _ => ()
  }
  Ok(())
}

///|
fn Resolver::eval_bound_arg(
  self : Resolver,
  bound : BoundExpr,
  frame : Frame,
  scope : RelationScope,
  transforms : Array[@rq.Transform],
  mode : ExprMode,
  span : @syntax.Span,
) -> Result[LoweredExpr, SemanticError] {
  match self.step(span) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  match self.enter_eval_depth(span) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let bound_ctx : EvalCtx = {
    env: bound.env,
    active_calls: bound.active_calls,
    active_vars: bound.active_vars,
  }
  let res = self.lower_expr(
    bound.expr,
    frame,
    scope,
    transforms,
    mode,
    bound_ctx,
  )
  self.leave_eval_depth()
  res
}

///|
fn Resolver::lower_non_var_resolved_ident(
  self : Resolver,
  resolved : ResolvedBinding,
  display : String,
  span : @syntax.Span,
) -> Result[LoweredExpr, SemanticError] {
  let _ = self
  match resolved {
    User(Func(_, fname, _, _, _, _, _)) =>
      Err(
        SemanticError::new(
          InvalidArity,
          "function `\{fname}` requires arguments",
          span,
        ),
      )
    User(TypeDef(_, tname, _, _, _)) =>
      Err(
        SemanticError::new(
          InvalidArgument,
          "type `\{tname}` cannot be used as a value",
          span,
        ),
      )
    StdType(_) =>
      Err(
        SemanticError::new(
          InvalidArgument,
          "type `\{display}` cannot be used as a value",
          span,
        ),
      )
    StdBuiltin(spec) =>
      if spec.min_args == 0 && spec.max_args == Some(0) {
        Ok({
          expr: { kind: BuiltinCall(spec.canonical, []), span, },
          atomic_window: None,
        })
      } else {
        Err(
          SemanticError::new(
            InvalidArity,
            "function `\{spec.canonical}` requires arguments",
            span,
          ),
        )
      }
    StdCast =>
      Err(SemanticError::new(InvalidArity, "`as` requires arguments", span))
    StdTransform(tname) =>
      Err(
        SemanticError::new(
          InvalidArgument,
          "transform `\{tname}` cannot be used as a scalar value",
          span,
        ),
      )
    Module(_) | StdModule(_) =>
      Err(
        SemanticError::new(
          InvalidArgument,
          "module `\{display}` cannot be used as a scalar value",
          span,
        ),
      )
    _ =>
      Err(
        SemanticError::new(
          UndefinedIdent,
          "unknown identifier `\{display}`",
          span,
        ),
      )
  }
}

///|
fn Resolver::eval_scalar_var(
  self : Resolver,
  bid : Int32,
  vname : String,
  vexpr : @syntax.Expr,
  vkind : @syntax.VarKind,
  venv : Env,
  frame : Frame,
  scope : RelationScope,
  transforms : Array[@rq.Transform],
  mode : ExprMode,
  ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[LoweredExpr, SemanticError] {
  let mut cur_bid = bid
  let mut cur_vname = vname
  let mut cur_vexpr = vexpr
  let mut cur_vkind = vkind
  let mut cur_venv = venv
  let mut cur_span = span
  let cur_vars = ctx.active_vars.copy()
  while true {
    if cur_vkind == Into {
      return Err(
        SemanticError::new(
          InvalidArgument,
          "relation `\{cur_vname}` (defined with `into`) cannot be used as a scalar expression",
          cur_span,
        ),
      )
    }
    if cur_vars.contains(cur_bid) {
      return Err(
        SemanticError::new(
          RecursionDetected,
          "cyclic variable reference detected for `\{cur_vname}`",
          cur_span,
        ),
      )
    }
    match self.step(cur_span) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
    cur_vars.push(cur_bid)
    let u = strip_parens(cur_vexpr)
    match u.kind {
      Ident(parts) => {
        // Pure variable alias chain (`let a = b; let b = c; ...`): unwrap iteratively
        // in O(1) stack depth while matching `lower_ident` scoping precedence:
        // - Single-segment: defer `*`/`this`/`that`, `Param`, and explicit `Single` frame/join columns.
        // - Multi-segment: defer `this.*`/`that.*` exclusively to relation scope (never `module this`/`that`).
        let can_follow_lexical_var = if parts.is_empty() {
          false
        } else if parts.length() == 1 {
          let single = parts[0]
          if single == "*" || single == "this" || single == "that" {
            false
          } else {
            let is_param = cur_venv.lookup(parts) is Some(Param(_))
            let single_lookup : FrameLookup = match mode {
              PureScalar => NotFound
              Join(left, right) =>
                lookup_join_single(left.frame, right.frame, single)
              _ =>
                self.lookup_derive_input(
                  frame,
                  single,
                  frame.find_single(single),
                )
            }
            !is_param && single_lookup is NotFound
          }
        } else {
          parts[0] != "this" && parts[0] != "that"
        }
        if can_follow_lexical_var {
          match self.resolve_env_lookup(cur_venv, parts, u.span) {
            Ok(Some(User(Var(nbid, nvname, nvexpr, nvkind, nvenv, _)))) => {
              cur_bid = nbid
              cur_vname = nvname
              cur_vexpr = nvexpr
              cur_vkind = nvkind
              cur_venv = nvenv
              cur_span = u.span
              continue
            }
            Ok(Some(other)) =>
              return self.lower_non_var_resolved_ident(
                other,
                join_parts(parts),
                u.span,
              )
            Err(e) => return Err(e)
            Ok(None) => break
          }
        }
        break
      }
      _ => break
    }
  }
  let var_ctx : EvalCtx = {
    env: cur_venv,
    active_calls: ctx.active_calls,
    active_vars: cur_vars,
  }
  self.lower_expr(cur_vexpr, frame, scope, transforms, mode, var_ctx)
}

///|
/// Whether any explicit `Single` column candidate exists for `name` in the
/// active frame mode. Wildcard-only ambiguity (no explicit candidate) is
/// deferred until after lexical scalar/function bindings are consulted so
/// `let` scalars keep precedence over open-table wildcards.
fn has_explicit_single_candidate(
  frame : Frame,
  mode : ExprMode,
  name : String,
) -> Bool {
  match mode {
    PureScalar => false
    Join(left, right) => {
      let l : Bool = match left.frame.find_single(name) {
        NotFound => false
        _ => true
      }
      let r : Bool = match right.frame.find_single(name) {
        NotFound => false
        _ => true
      }
      l || r
    }
    _ =>
      match frame.find_single(name) {
        NotFound => false
        _ => true
      }
  }
}

///|
/// Resolve an identifier path in expression position following PRQL scoping rules:
/// 1. Local function parameter (`Param`)
/// 2. Qualified `this.col` / `that.col` / module binding / `alias.col`
/// 3. Explicit `Single` column in `Frame`
/// 4. Scalar `let` binding in `Env`
/// 5. `All` wildcard materialization in `Frame`
fn Resolver::lower_ident(
  self : Resolver,
  parts : Array[String],
  frame : Frame,
  scope : RelationScope,
  transforms : Array[@rq.Transform],
  mode : ExprMode,
  ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[LoweredExpr, SemanticError] {
  if parts.is_empty() {
    return Err(SemanticError::new(UndefinedIdent, "empty identifier", span))
  }
  let display = join_parts(parts)
  if parts.length() == 1 {
    let name = parts[0]
    if name == "*" {
      return Err(
        SemanticError::new(
          InvalidArgument,
          "wildcard `*` cannot be used in a scalar expression",
          span,
        ),
      )
    }
    if name == "this" || name == "that" {
      return Err(
        SemanticError::new(
          InvalidArgument,
          "`\{name}` refers to a relation, not a scalar column",
          span,
          hint="qualify a column like `\{name}.col`, or parenthesize calls like `(rank this) <= 3`",
        ),
      )
    }
    // 1. Local function parameter takes top precedence.
    match ctx.env.lookup([name]) {
      Some(Param(arg)) =>
        return self.eval_bound_arg(arg, frame, scope, transforms, mode, span)
      _ => ()
    }
    // 2. Unified explicit `Single` + unknown-wildcard candidate resolution.
    let unqualified : FrameLookup = match mode {
      PureScalar => NotFound
      Join(left, right) =>
        self.lookup_unqualified_joined(left.frame, right.frame, name)
      _ =>
        self.lookup_derive_input(
          frame,
          name,
          self.lookup_unqualified_frame(frame, name),
        )
    }
    match unqualified {
      FoundSingle(cid, _, _) => {
        let cid = self.open_group_keys.get(cid).unwrap_or(cid)
        match self.check_aggregate_column(cid, mode, display, span) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
        return Ok({
          expr: { kind: ColumnRef(cid), span, },
          atomic_window: None,
        })
      }
      Ambiguous(msg) =>
        if has_explicit_single_candidate(frame, mode, name) {
          return Err(SemanticError::new(AmbiguousColumn, msg, span))
        }
      _ => ()
    }
    // 3. Lexical scalar `let`, `import`, or `type` binding (checked before `All` wildcard
    // so `let tax = 0.1`, `type MyInt = int`, and broken imports never fall through to `t.*`).
    match self.resolve_env_lookup(ctx.env, [name], span) {
      Ok(Some(User(Var(bid, vname, vexpr, vkind, venv, _)))) =>
        return self.eval_scalar_var(
          bid, vname, vexpr, vkind, venv, frame, scope, transforms, mode, ctx, span,
        )
      Ok(Some(User(Func(_, fname, _, _, _, _, _)))) =>
        return Err(
          SemanticError::new(
            InvalidArity,
            "function `\{fname}` requires arguments",
            span,
          ),
        )
      Ok(Some(User(CurrentRelation))) =>
        return Err(
          SemanticError::new(
            InvalidArgument,
            "relation parameter `\{name}` cannot be used as a scalar value",
            span,
          ),
        )
      Ok(Some(User(TypeDef(_, tname, _, _, _)))) =>
        return Err(
          SemanticError::new(
            InvalidArgument,
            "type `\{tname}` cannot be used as a value",
            span,
          ),
        )
      Ok(Some(StdType(_))) =>
        return Err(
          SemanticError::new(
            InvalidArgument,
            "type `\{display}` cannot be used as a value",
            span,
          ),
        )
      Ok(Some(StdBuiltin(spec))) =>
        if spec.min_args == 0 && spec.max_args == Some(0) {
          return Ok({
            expr: { kind: BuiltinCall(spec.canonical, []), span, },
            atomic_window: None,
          })
        } else {
          return Err(
            SemanticError::new(
              InvalidArity,
              "function `\{spec.canonical}` requires arguments",
              span,
            ),
          )
        }
      Ok(Some(StdCast)) =>
        return Err(
          SemanticError::new(InvalidArity, "`as` requires arguments", span),
        )
      Ok(Some(StdTransform(tname))) =>
        return Err(
          SemanticError::new(
            InvalidArgument,
            "transform `\{tname}` cannot be used as a scalar value",
            span,
          ),
        )
      Ok(Some(Module(_))) | Ok(Some(StdModule(_))) =>
        return Err(
          SemanticError::new(
            InvalidArgument,
            "module `\{display}` cannot be used as a scalar value",
            span,
          ),
        )
      Err(e) => return Err(e)
      _ => ()
    }
    // 4. `All` wildcard materialization from the deferred candidate result.
    let wc_lookup : FrameLookup = match unqualified {
      FoundWildcard(tid, tref_id, wc_cid, alias_name) =>
        FoundWildcard(tid, tref_id, wc_cid, alias_name)
      Ambiguous(msg) => Ambiguous(msg)
      _ => NotFound
    }
    let cid = match self.resolve_frame_lookup(wc_lookup, name, span) {
      Ok(c) => c
      Err(e) => return Err(e)
    }
    match self.check_aggregate_column(cid, mode, display, span) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
    return Ok({ expr: { kind: ColumnRef(cid), span, }, atomic_window: None, })
  }
  // Multi-segment identifier (`a.b` or `mod.sub.val`).
  // Check `module` / `import` bindings first (unless explicitly `this.*` or `that.*`).
  if parts[0] != "this" && parts[0] != "that" {
    match self.resolve_env_lookup(ctx.env, parts, span) {
      Ok(Some(User(Var(bid, vname, vexpr, vkind, venv, _)))) =>
        return self.eval_scalar_var(
          bid, vname, vexpr, vkind, venv, frame, scope, transforms, mode, ctx, span,
        )
      Ok(Some(User(Func(_, fname, _, _, _, _, _)))) =>
        return Err(
          SemanticError::new(
            InvalidArity,
            "function `\{fname}` requires arguments",
            span,
          ),
        )
      Ok(Some(User(TypeDef(_, tname, _, _, _)))) =>
        return Err(
          SemanticError::new(
            InvalidArgument,
            "type `\{tname}` cannot be used as a value",
            span,
          ),
        )
      Ok(Some(StdType(_))) =>
        return Err(
          SemanticError::new(
            InvalidArgument,
            "type `\{display}` cannot be used as a value",
            span,
          ),
        )
      Ok(Some(StdBuiltin(spec))) =>
        if spec.min_args == 0 && spec.max_args == Some(0) {
          return Ok({
            expr: { kind: BuiltinCall(spec.canonical, []), span, },
            atomic_window: None,
          })
        } else {
          return Err(
            SemanticError::new(
              InvalidArity,
              "function `\{spec.canonical}` requires arguments",
              span,
            ),
          )
        }
      Ok(Some(StdCast)) =>
        return Err(
          SemanticError::new(InvalidArity, "`as` requires arguments", span),
        )
      Ok(Some(StdTransform(tname))) =>
        return Err(
          SemanticError::new(
            InvalidArgument,
            "transform `\{tname}` cannot be used as a scalar value",
            span,
          ),
        )
      Ok(Some(Module(_))) | Ok(Some(StdModule(_))) =>
        return Err(
          SemanticError::new(
            InvalidArgument,
            "module `\{display}` cannot be used as a scalar value",
            span,
          ),
        )
      Err(e) => return Err(e)
      _ => ()
    }
    match lookup_builtin(parts) {
      Some(spec) if spec.min_args == 0 && spec.max_args == Some(0) =>
        return Ok({
          expr: { kind: BuiltinCall(spec.canonical, []), span, },
          atomic_window: None,
        })
      _ => ()
    }
  }
  if parts.length() != 2 {
    return Err(
      SemanticError::new(
        UndefinedIdent,
        "undefined qualified identifier `\{display}`",
        span,
      ),
    )
  }
  let alias_name = parts[0]
  let col_name = parts[1]
  if col_name == "*" {
    return Err(
      SemanticError::new(
        InvalidArgument,
        "wildcard `\{display}` cannot be used in a scalar expression",
        span,
      ),
    )
  }
  let lookup : FrameLookup = match mode {
    PureScalar => NotFound
    Join(left, right) =>
      self.lookup_join_qualified_with_schema(left, right, alias_name, col_name)
    _ =>
      if alias_name == "this" {
        self.lookup_derive_input(
          frame,
          col_name,
          self.lookup_unqualified_frame(frame, col_name),
        )
      } else {
        self.lookup_qualified_with_schema(frame, scope, alias_name, col_name)
      }
  }
  let cid = match self.resolve_frame_lookup(lookup, display, span) {
    Ok(c) => c
    Err(e) => return Err(e)
  }
  match self.check_aggregate_column(cid, mode, display, span) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  Ok({ expr: { kind: ColumnRef(cid), span, }, atomic_window: None, })
}

///|
/// Lower an inline scalar pipeline `a | f | g` right-associatively:
/// calls the final stage `stages[last]` with the prefix `stages[0..<last]` packed as
/// a single lazy `BoundExpr` thunk in the final positional argument slot, eliminating
/// duplicate evaluation and orphan window `Compute` transforms.
fn Resolver::lower_scalar_pipeline(
  self : Resolver,
  stages : Array[@syntax.Expr],
  frame : Frame,
  scope : RelationScope,
  transforms : Array[@rq.Transform],
  mode : ExprMode,
  ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[LoweredExpr, SemanticError] {
  if stages.is_empty() {
    return Err(
      SemanticError::new(InvalidTransform, "empty scalar pipeline", span),
    )
  }
  if stages.length() == 1 {
    return self.lower_expr(stages[0], frame, scope, transforms, mode, ctx)
  }
  match self.step(span) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let last_idx = stages.length() - 1
  let stage_u = strip_parens(stages[last_idx])
  let (callee, raw_args, named_args) : (
    @syntax.Expr,
    Array[@syntax.Expr],
    Array[@syntax.NamedArg],
  ) = match stage_u.kind {
    FuncCall(c, a, na) => (c, a, na)
    Ident(_) | Func(_, _, _, _) => (stage_u, [], [])
    _ =>
      return Err(
        SemanticError::new(
          InvalidTransform,
          "invalid stage in scalar pipeline; expected a function or `std.*` call",
          stage_u.span,
        ),
      )
  }
  let call_args : Array[BoundExpr] = []
  for a in raw_args {
    call_args.push({
      expr: a,
      env: ctx.env,
      active_calls: ctx.active_calls,
      active_vars: ctx.active_vars,
    })
  }
  let prefix_expr : @syntax.Expr = if last_idx == 1 {
    stages[0]
  } else {
    let prefix_stages : Array[@syntax.Expr] = []
    for j in 0..<last_idx {
      prefix_stages.push(stages[j])
    }
    {
      kind: Pipeline(prefix_stages),
      span: stages[0].span.merge(stages[last_idx - 1].span),
    }
  }
  call_args.push({
    expr: prefix_expr,
    env: ctx.env,
    active_calls: ctx.active_calls,
    active_vars: ctx.active_vars,
  })
  self.lower_call(
    callee,
    call_args,
    named_args,
    frame,
    scope,
    transforms,
    mode,
    ctx,
    stage_u.span,
  )
}

///|
/// Lower a scalar/window/aggregate call (`FuncCall`, user function, partial application,
/// `as` cast, or `std.*` builtin).
fn Resolver::lower_call(
  self : Resolver,
  callee : @syntax.Expr,
  args : Array[BoundExpr],
  named_args : Array[@syntax.NamedArg],
  frame : Frame,
  scope : RelationScope,
  transforms : Array[@rq.Transform],
  mode : ExprMode,
  ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[LoweredExpr, SemanticError] {
  let (callee_u, callee_ctx) = match self.unwrap_syntax_arg(callee, ctx) {
    Ok(pair) => pair
    Err(e) => return Err(e)
  }
  let shadow : StaticFrameShadow = match mode {
    PureScalar => NoShadow
    Join(left, right) => JoinFrames(left.frame, right.frame)
    _ => SingleFrame(frame)
  }
  match callee_u.kind {
    Func(pos_p, named_p, ret_ty, body) =>
      self.call_user_func_scalar(
        -1,
        "<lambda>",
        pos_p,
        named_p,
        ret_ty,
        body,
        callee_ctx.env,
        callee_ctx.env,
        args,
        named_args,
        frame,
        scope,
        transforms,
        mode,
        ctx,
        span,
      )
    FuncCall(_, _, _) =>
      match self.resolve_callable(callee_u, callee_ctx, shadow) {
        Ok(
          Some(
            UserClosure(
              bid,
              fname,
              decl_env,
              bound_env,
              pos_p,
              named_p,
              ret_ty,
              body,
            ),
          ),
        ) =>
          self.call_user_func_scalar(
            bid, fname, pos_p, named_p, ret_ty, body, decl_env, bound_env, args,
            named_args, frame, scope, transforms, mode, ctx, span,
          )
        Ok(Some(StdBuiltinPartial(spec, prev_bound))) => {
          let merged = prev_bound.copy()
          for a in args {
            merged.push(a)
          }
          self.lower_builtin_call(
            spec, merged, named_args, frame, scope, transforms, mode, ctx, span,
          )
        }
        Ok(Some(StdCastPartial(prev_bound))) => {
          let merged = prev_bound.copy()
          for a in args {
            merged.push(a)
          }
          self.lower_cast_call(
            merged, named_args, frame, scope, transforms, mode, ctx, span,
          )
        }
        Ok(Some(StdTransformPartial(tname, _, _))) =>
          Err(
            SemanticError::new(
              InvalidTransform,
              "relational transform `\{tname}` cannot be called in scalar context",
              callee_u.span,
            ),
          )
        Ok(None) =>
          Err(
            SemanticError::new(
              InvalidTransform,
              "expression is not callable",
              callee_u.span,
            ),
          )
        Err(e) => Err(e)
      }
    Ident(parts) => {
      // 1. User-defined function, partially-applied `let`, imported `std.*` builtin/cast, or lexical binding.
      match self.resolve_env_lookup(callee_ctx.env, parts, callee_u.span) {
        Ok(Some(User(Func(bid, fname, pos_p, named_p, ret_ty, body, fenv)))) =>
          return self.call_user_func_scalar(
            bid, fname, pos_p, named_p, ret_ty, body, fenv, fenv, args, named_args,
            frame, scope, transforms, mode, ctx, span,
          )
        Ok(Some(User(Var(_, _, _, Let, _, _)))) =>
          match self.resolve_callable(callee_u, callee_ctx, shadow) {
            Ok(
              Some(
                UserClosure(
                  bid,
                  fname,
                  decl_env,
                  bound_env,
                  pos_p,
                  named_p,
                  ret_ty,
                  body,
                ),
              ),
            ) =>
              return self.call_user_func_scalar(
                bid, fname, pos_p, named_p, ret_ty, body, decl_env, bound_env, args,
                named_args, frame, scope, transforms, mode, ctx, span,
              )
            Ok(Some(StdBuiltinPartial(spec, prev_bound))) => {
              let merged = prev_bound.copy()
              for a in args {
                merged.push(a)
              }
              return self.lower_builtin_call(
                spec, merged, named_args, frame, scope, transforms, mode, ctx, span,
              )
            }
            Ok(Some(StdCastPartial(prev_bound))) => {
              let merged = prev_bound.copy()
              for a in args {
                merged.push(a)
              }
              return self.lower_cast_call(
                merged, named_args, frame, scope, transforms, mode, ctx, span,
              )
            }
            Ok(Some(StdTransformPartial(tname, _, _))) =>
              return Err(
                SemanticError::new(
                  InvalidTransform,
                  "relational transform `\{tname}` cannot be called in scalar context",
                  callee_u.span,
                ),
              )
            Ok(None) =>
              return Err(
                SemanticError::new(
                  InvalidTransform,
                  "binding `\{join_parts(parts)}` is not callable",
                  callee_u.span,
                ),
              )
            Err(e) => return Err(e)
          }
        Ok(Some(StdCast)) =>
          return self.lower_cast_call(
            args, named_args, frame, scope, transforms, mode, ctx, span,
          )
        Ok(Some(StdBuiltin(spec))) =>
          return self.lower_builtin_call(
            spec, args, named_args, frame, scope, transforms, mode, ctx, span,
          )
        Ok(Some(User(TypeDef(_, tname, _, _, _)))) =>
          return Err(
            SemanticError::new(
              InvalidArgument,
              "type `\{tname}` is not callable",
              callee_u.span,
            ),
          )
        Ok(Some(StdType(_))) =>
          return Err(
            SemanticError::new(
              InvalidArgument,
              "type `\{join_parts(parts)}` is not callable",
              callee_u.span,
            ),
          )
        Ok(Some(StdTransform(tname))) =>
          return Err(
            SemanticError::new(
              InvalidTransform,
              "relational transform `\{tname}` cannot be called in scalar context",
              callee_u.span,
            ),
          )
        Ok(Some(Module(_))) | Ok(Some(StdModule(_))) =>
          return Err(
            SemanticError::new(
              InvalidTransform,
              "module `\{join_parts(parts)}` is not callable",
              callee_u.span,
            ),
          )
        Err(e) => return Err(e)
        Ok(Some(_)) | Ok(None) => ()
      }
      // 2. Type cast `as` / `std.as`.
      if is_cast_ident(parts) {
        return self.lower_cast_call(
          args, named_args, frame, scope, transforms, mode, ctx, span,
        )
      }
      // 3. Built-in `std.*` function.
      match lookup_builtin(parts) {
        Some(spec) =>
          self.lower_builtin_call(
            spec, args, named_args, frame, scope, transforms, mode, ctx, span,
          )
        None =>
          Err(
            SemanticError::new(
              UndefinedIdent,
              "unknown function `\{join_parts(parts)}`",
              callee_u.span,
            ),
          )
      }
    }
    _ =>
      Err(
        SemanticError::new(
          InvalidTransform,
          "expression is not callable",
          callee_u.span,
        ),
      )
  }
}

///|
/// Invoke a user-defined function in scalar / expression position.
fn Resolver::call_user_func_scalar(
  self : Resolver,
  bid : Int32,
  fname : String,
  pos_params : Array[@syntax.FuncParam],
  named_params : Array[@syntax.FuncParam],
  return_ty : String?,
  body : @syntax.Expr,
  decl_env : Env,
  bound_env : Env,
  args : Array[BoundExpr],
  named_args : Array[@syntax.NamedArg],
  frame : Frame,
  scope : RelationScope,
  transforms : Array[@rq.Transform],
  mode : ExprMode,
  caller_ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[LoweredExpr, SemanticError] {
  match self.step(span) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  if bid >= 0 && caller_ctx.active_calls.contains(bid) {
    return Err(
      SemanticError::new(
        RecursionDetected,
        "recursive call detected for function `\{fname}`",
        span,
      ),
    )
  }
  match self.enter_call(span) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let res = self.call_user_func_scalar_body(
    bid, fname, pos_params, named_params, return_ty, body, decl_env, bound_env, args,
    named_args, frame, scope, transforms, mode, caller_ctx, span,
  )
  self.leave_call()
  res
}

///|
fn Resolver::call_user_func_scalar_body(
  self : Resolver,
  bid : Int32,
  fname : String,
  pos_params : Array[@syntax.FuncParam],
  named_params : Array[@syntax.FuncParam],
  return_ty : String?,
  body : @syntax.Expr,
  decl_env : Env,
  bound_env : Env,
  args : Array[BoundExpr],
  named_args : Array[@syntax.NamedArg],
  frame : Frame,
  scope : RelationScope,
  transforms : Array[@rq.Transform],
  mode : ExprMode,
  caller_ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[LoweredExpr, SemanticError] {
  if args.length() != pos_params.length() {
    return Err(
      SemanticError::new(
        InvalidArity,
        "function `\{fname}` expects \{pos_params.length()} positional argument(s), got \{args.length()}",
        span,
      ),
    )
  }
  let child_env = Env::new(Some(bound_env))
  for i in 0..<pos_params.length() {
    child_env.bindings.set(pos_params[i].name, Param(args[i]))
  }
  let provided_named : Map[String, @syntax.Expr] = Map([])
  for na in named_args {
    if provided_named.contains(na.name) {
      return Err(
        SemanticError::new(
          DuplicateNamedArg,
          "duplicate named argument `\{na.name}` in call to `\{fname}`",
          na.span,
        ),
      )
    }
    let mut found = false
    for np in named_params {
      if np.name == na.name {
        found = true
        break
      }
    }
    if !found {
      return Err(
        SemanticError::new(
          UnknownNamedArg,
          "unknown named argument `\{na.name}` in call to `\{fname}`",
          na.span,
        ),
      )
    }
    provided_named.set(na.name, na.value)
  }
  let body_calls = caller_ctx.active_calls.copy()
  if bid >= 0 {
    body_calls.push(bid)
  }
  for np in named_params {
    match provided_named.get(np.name) {
      Some(val_expr) => {
        let thunk : BoundExpr = {
          expr: val_expr,
          env: caller_ctx.env,
          active_calls: caller_ctx.active_calls,
          active_vars: caller_ctx.active_vars,
        }
        child_env.bindings.set(np.name, Param(thunk))
      }
      None =>
        match np.default_value {
          Some(def_expr) => {
            let thunk : BoundExpr = {
              expr: def_expr,
              env: decl_env,
              active_calls: body_calls,
              active_vars: caller_ctx.active_vars,
            }
            child_env.bindings.set(np.name, Param(thunk))
          }
          None =>
            return Err(
              SemanticError::new(
                InvalidArgument,
                "missing default value for named parameter `\{np.name}`",
                np.span,
              ),
            )
        }
    }
  }
  let shadow : StaticFrameShadow = match mode {
    PureScalar => NoShadow
    Join(left, right) => JoinFrames(left.frame, right.frame)
    _ => SingleFrame(frame)
  }
  match
    self.validate_func_param_types(
      fname, pos_params, args, false, named_params, provided_named, caller_ctx, decl_env,
      body_calls, shadow, span,
    ) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let expected_ret = match
    self.validate_func_return_type(fname, return_ty, decl_env, span) {
    Ok(r) => r
    Err(e) => return Err(e)
  }
  let body_ctx : EvalCtx = {
    env: child_env,
    active_calls: body_calls,
    active_vars: caller_ctx.active_vars,
  }
  if self.policy.strict_return_types {
    match expected_ret {
      Some(exp_r) =>
        match
          self.validate_expr_against_expected(
            fname, "return value", return_ty, exp_r, body, body_ctx, shadow,
          ) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
      None => ()
    }
  }
  self.lower_expr(body, frame, scope, transforms, mode, body_ctx)
}
