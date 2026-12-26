///|
/// Lower `as <type> <expr>` or `<expr> | as <type>` into `@rq.ExprKind::Cast(expr, ty)`.
/// Never resolves the type identifier as a column.
fn Resolver::lower_cast_call(
  self : Resolver,
  args : Array[BoundExpr],
  named_args : Array[@syntax.NamedArg],
  frame : Frame,
  scope : RelationScope,
  transforms : Array[@rq.Transform],
  mode : ExprMode,
  ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[LoweredExpr, SemanticError] {
  let _ = ctx
  match reject_named_args("as", named_args) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  if args.length() != 2 {
    return Err(
      SemanticError::new(
        InvalidArity,
        "`as` expects 2 arguments (`type` and `value`), got \{args.length()}",
        span,
      ),
    )
  }
  let ty_name = match extract_cast_type_name(args[0], span) {
    Ok(t) => t
    Err(e) => return Err(e)
  }
  let val = match
    self.eval_bound_arg(
      args[1],
      frame,
      scope,
      transforms,
      child_mode(mode),
      span,
    ) {
    Ok(v) => v.expr
    Err(e) => return Err(e)
  }
  Ok({ expr: { kind: Cast(val, ty_name), span, }, atomic_window: None, })
}

///|
fn extract_cast_type_name(
  bound : BoundExpr,
  span : @syntax.Span,
) -> Result[String, SemanticError] {
  let u = strip_parens(bound.expr)
  match u.kind {
    Ident([single]) if single != "*" =>
      // Follow parameter thunk if a user function passed the type as a parameter.
      match bound.env.lookup([single]) {
        Some(Param(inner_arg)) => extract_cast_type_name(inner_arg, span)
        _ => Ok(single)
      }
    Ident(parts) if !parts.is_empty() && !parts.contains("*") =>
      Ok(join_parts(parts))
    Literal(String(s)) | Literal(RawString(s)) if !s.trim().is_empty() => Ok(s)
    _ =>
      Err(
        SemanticError::new(
          InvalidArgument,
          "invalid type name in `as` cast; expected a type identifier like `int` or string like `\"varchar(64)\"`",
          u.span,
        ),
      )
  }
}

///|
/// Validate and lower the container operand of `in` / `std.in`.
fn Resolver::lower_in_container(
  self : Resolver,
  container_expr : @syntax.Expr,
  frame : Frame,
  scope : RelationScope,
  transforms : Array[@rq.Transform],
  mode : ExprMode,
  ctx : EvalCtx,
) -> Result[@rq.Expr, SemanticError] {
  let u = strip_parens(container_expr)
  let lowered : @rq.Expr = match u.kind {
    Tuple(items) => {
      let arr : Array[@rq.Expr] = []
      for it in items {
        let v = match self.lower_expr(it, frame, scope, transforms, mode, ctx) {
          Ok(l) => l.expr
          Err(e) => return Err(e)
        }
        arr.push(v)
      }
      { kind: Array(arr), span: u.span, }
    }
    _ =>
      match self.lower_expr(u, frame, scope, transforms, mode, ctx) {
        Ok(l) => l.expr
        Err(e) => return Err(e)
      }
  }
  validate_in_container(lowered)
}

///|
fn Resolver::lower_in_container_bound(
  self : Resolver,
  bound : BoundExpr,
  frame : Frame,
  scope : RelationScope,
  transforms : Array[@rq.Transform],
  mode : ExprMode,
  span : @syntax.Span,
) -> Result[@rq.Expr, SemanticError] {
  let _ = span
  let bound_ctx : EvalCtx = {
    env: bound.env,
    active_calls: bound.active_calls,
    active_vars: bound.active_vars,
  }
  self.lower_in_container(bound.expr, frame, scope, transforms, mode, bound_ctx)
}

///|
fn validate_in_container(
  container : @rq.Expr,
) -> Result[@rq.Expr, SemanticError] {
  match container.kind {
    Array(items) =>
      if items.is_empty() {
        Err(
          SemanticError::new(
            InvalidArgument,
            "empty array `[]` is not allowed as the right-hand side of `in`",
            container.span,
            hint="provide at least one element or a range such as `1..10`",
          ),
        )
      } else {
        Ok(container)
      }
    Range(None, None) =>
      Err(
        SemanticError::new(
          InvalidArgument,
          "unbounded range `..` is not allowed in `in`",
          container.span,
        ),
      )
    Range(_, _) | Param(_) => Ok(container)
    _ =>
      Err(
        SemanticError::new(
          InvalidArgument,
          "`in` expects a range (`a..b`) or non-empty array (`[...]`) as container",
          container.span,
        ),
      )
  }
}

///|
fn is_bound_relation_placeholder(bound : BoundExpr) -> Bool {
  if is_relation_placeholder(bound.expr) {
    return true
  }
  match strip_parens(bound.expr).kind {
    Ident([single]) =>
      match bound.env.lookup([single]) {
        Some(Param(inner)) => is_bound_relation_placeholder(inner)
        _ => false
      }
    _ => false
  }
}

///|
/// Lower a `std.*` built-in call, enforcing arity, context rules (`Aggregate` vs `Window`
/// vs `Scalar`), `this`/`*` relation placeholders, `lag`/`lead` default offset `1`,
/// `std.in` `[value, container]` normalization, and atomic window `Compute` hoisting.
fn Resolver::lower_builtin_call(
  self : Resolver,
  spec : BuiltinSpec,
  args : Array[BoundExpr],
  named_args : Array[@syntax.NamedArg],
  frame : Frame,
  scope : RelationScope,
  transforms : Array[@rq.Transform],
  mode : ExprMode,
  ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[LoweredExpr, SemanticError] {
  let _ = ctx
  match reject_named_args(spec.canonical, named_args) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let argc : Int32 = args.length()
  if argc < spec.min_args {
    return Err(
      SemanticError::new(
        InvalidArity,
        "`\{spec.canonical}` expects at least \{spec.min_args} argument(s), got \{argc}",
        span,
      ),
    )
  }
  match spec.max_args {
    Some(max_a) if argc > max_a =>
      return Err(
        SemanticError::new(
          InvalidArity,
          "`\{spec.canonical}` expects at most \{max_a} argument(s), got \{argc}",
          span,
        ),
      )
    _ => ()
  }
  // Special handling for `std.in`: PRQL call syntax is `in <container> <value>` (or `value | in <container>`),
  // normalized to RQ `BuiltinCall("std.in", [value, container])` to match `value in container`.
  if spec.canonical == "std.in" {
    let c_mode = child_mode(mode)
    let container = match
      self.lower_in_container_bound(
        args[0],
        frame,
        scope,
        transforms,
        c_mode,
        span,
      ) {
      Ok(c) => c
      Err(e) => return Err(e)
    }
    let val = match
      self.eval_bound_arg(args[1], frame, scope, transforms, c_mode, span) {
      Ok(v) => v.expr
      Err(e) => return Err(e)
    }
    return Ok({
      expr: { kind: BuiltinCall("std.in", [val, container]), span, },
      atomic_window: None,
    })
  }
  match spec.kind {
    Scalar => {
      let c_mode = child_mode(mode)
      let lowered_args : Array[@rq.Expr] = []
      for a in args {
        let v = match
          self.eval_bound_arg(a, frame, scope, transforms, c_mode, span) {
          Ok(l) => l.expr
          Err(e) => return Err(e)
        }
        lowered_args.push(v)
      }
      Ok({
        expr: { kind: BuiltinCall(spec.canonical, lowered_args), span, },
        atomic_window: None,
      })
    }
    Aggregate =>
      match mode {
        InsideAggregate =>
          Err(
            SemanticError::new(
              NestedAggregation,
              "nested aggregation `\{spec.canonical}` is not allowed inside another aggregate function",
              span,
            ),
          )
        Aggregate(_) => {
          let lowered_args = match
            self.lower_builtin_args_with_placeholder(
              spec,
              args,
              frame,
              scope,
              transforms,
              InsideAggregate,
              span,
            ) {
            Ok(a) => a
            Err(e) => return Err(e)
          }
          Ok({
            expr: { kind: BuiltinCall(spec.canonical, lowered_args), span, },
            atomic_window: None,
          })
        }
        Row(true, top_level_atomic_ok) => {
          // Aggregate call inside `derive` / `select` / `filter` is automatically
          // promoted to a window computation using current partition, sort, and frame.
          let lowered_args = match
            self.lower_builtin_args_with_placeholder(
              spec,
              args,
              frame,
              scope,
              transforms,
              Row(true, false),
              span,
            ) {
            Ok(a) => a
            Err(e) => return Err(e)
          }
          self.emit_or_return_atomic_window(
            spec, lowered_args, frame, transforms, top_level_atomic_ok, span,
          )
        }
        Row(false, _) | PureScalar | Join(_, _) =>
          Err(
            SemanticError::new(
              InvalidArgument,
              "aggregate function `\{spec.canonical}` is not allowed in this context",
              span,
            ),
          )
      }
    Window =>
      match mode {
        Row(true, top_level_atomic_ok) => {
          // Allow nested window and promoted aggregate expressions inside
          // `rank` / `rank_dense` / `row_number` arguments per PRQL 0.13.14;
          // the SQL planner handles CTE execution retention vs pruning.
          let arg_mode = Row(true, false)
          let lowered_args = match
            self.lower_builtin_args_with_placeholder(
              spec, args, frame, scope, transforms, arg_mode, span,
            ) {
            Ok(a) => a
            Err(e) => return Err(e)
          }
          // `lag col` / `lead col` defaults offset to `1` -> `[1, col]`.
          let normalized_args : Array[@rq.Expr] = if (
              spec.canonical == "std.lag" || spec.canonical == "std.lead"
            ) &&
            lowered_args.length() == 1 {
            [{ kind: Literal(Int("1")), span, }, lowered_args[0]]
          } else {
            lowered_args
          }
          self.emit_or_return_atomic_window(
            spec, normalized_args, frame, transforms, top_level_atomic_ok, span,
          )
        }
        Aggregate(_) | InsideAggregate =>
          Err(
            SemanticError::new(
              InvalidArgument,
              "window function `\{spec.canonical}` cannot be used inside `aggregate`",
              span,
            ),
          )
        Row(false, _) | PureScalar | Join(_, _) =>
          Err(
            SemanticError::new(
              InvalidArgument,
              "window function `\{spec.canonical}` is not allowed in this context",
              span,
            ),
          )
      }
  }
}

///|
fn Resolver::lower_builtin_args_with_placeholder(
  self : Resolver,
  spec : BuiltinSpec,
  args : Array[BoundExpr],
  frame : Frame,
  scope : RelationScope,
  transforms : Array[@rq.Transform],
  arg_mode : ExprMode,
  span : @syntax.Span,
) -> Result[Array[@rq.Expr], SemanticError] {
  if spec.accepts_relation_placeholder &&
    args.length() == 1 &&
    is_bound_relation_placeholder(args[0]) {
    return Ok([])
  }
  let lowered : Array[@rq.Expr] = []
  for a in args {
    let v = match
      self.eval_bound_arg(a, frame, scope, transforms, arg_mode, span) {
      Ok(l) => l.expr
      Err(e) => return Err(e)
    }
    lowered.push(v)
  }
  Ok(lowered)
}
