///|
/// Resolve a full relation expression (top-level query, `let`/`into` table, subquery)
/// into an `@rq.Relation`. Every `RelationKind::Pipeline` ends with a `Transform::Select`
/// whose `cids` match `Relation.columns` 1-to-1.
fn Resolver::resolve_relation_expr(
  self : Resolver,
  expr : @syntax.Expr,
  ctx : EvalCtx,
) -> Result[@rq.Relation, SemanticError] {
  match self.resolve_relation_expr_with_export(expr, ctx) {
    Ok((relation, _)) => Ok(relation)
    Err(e) => Err(e)
  }
}

///|
/// Resolve a relation expression and capture its immutable rel_export binding
/// contract aligned 1-to-1 with `Relation.columns`.
fn Resolver::resolve_relation_expr_with_export(
  self : Resolver,
  expr : @syntax.Expr,
  ctx : EvalCtx,
) -> Result[(@rq.Relation, RelationExport), SemanticError] {
  let state = match self.resolve_pipeline_state(expr, ctx, None) {
    Ok(s) => s
    Err(e) => return Err(e)
  }
  let select_cids = state.frame.to_select_cids()
  let rel_cols = state.frame.to_relation_columns()
  let rel_export = self.export_from_frame(state.frame)
  state.transforms.push(Select(select_cids))
  Ok(
    (
      { kind: Pipeline(state.transforms), columns: rel_cols, span: expr.span, },
      rel_export,
    ),
  )
}

///|
/// Resolve a pipeline expression starting either fresh (`initial: None`) or continuing
/// an active pipeline (`initial: Some(state)`).
fn Resolver::resolve_pipeline_state(
  self : Resolver,
  expr : @syntax.Expr,
  ctx : EvalCtx,
  initial : PipelineState?,
) -> Result[PipelineState, SemanticError] {
  let unwrapped = strip_parens(expr)
  let stages : Array[@syntax.Expr] = match unwrapped.kind {
    Pipeline(st) => st
    _ => [unwrapped]
  }
  if stages.is_empty() {
    return Err(
      SemanticError::new(InvalidTransform, "empty pipeline", expr.span),
    )
  }
  let (init_state, start_idx) : (PipelineState, Int32) = match initial {
    Some(existing) => (existing, 0)
    None =>
      if stages.length() >= 2 {
        match self.match_piped_from_text_stage(stages[0], stages[1], ctx) {
          Ok(Some((named_args, ft_span))) =>
            match
              self.resolve_from_text_pipeline(
                [stages[0]],
                named_args,
                ctx,
                ft_span,
              ) {
              Ok(s) => (s, 2)
              Err(e) => return Err(e)
            }
          Ok(None) =>
            match self.match_piped_read_file_stage(stages[0], stages[1], ctx) {
              Ok(Some((tr_name, named_args, rf_span))) =>
                match
                  self.resolve_read_file_pipeline(
                    tr_name,
                    [stages[0]],
                    named_args,
                    ctx,
                    rf_span,
                  ) {
                  Ok(s) => (s, 2)
                  Err(e) => return Err(e)
                }
              Ok(None) =>
                match self.resolve_pipeline_start(stages[0], ctx) {
                  Ok(s) => (s, 1)
                  Err(e) => return Err(e)
                }
              Err(e) => return Err(e)
            }
          Err(e) => return Err(e)
        }
      } else {
        match self.resolve_pipeline_start(stages[0], ctx) {
          Ok(s) => (s, 1)
          Err(e) => return Err(e)
        }
      }
  }
  let mut state = init_state
  for i in start_idx..<stages.length() {
    state = match self.apply_pipeline_stage(state, stages[i], ctx) {
      Ok(s) => s
      Err(e) => return Err(e)
    }
  }
  Ok(state)
}

///|
/// Resolve the first stage of a fresh relational pipeline (`from ...`, `let` table,
/// relation-producing custom function, or `CurrentRelation` parameter).
fn Resolver::resolve_pipeline_start(
  self : Resolver,
  stage : @syntax.Expr,
  ctx : EvalCtx,
) -> Result[PipelineState, SemanticError] {
  let unwrapped = strip_parens(stage)
  match unwrapped.kind {
    Pipeline(_) => {
      match self.enter_eval_depth(unwrapped.span) {
        Ok(_) => ()
        Err(e) => return Err(e)
      }
      let res = self.resolve_pipeline_state(unwrapped, ctx, None)
      self.leave_eval_depth()
      res
    }
    FuncCall(callee, args, named_args) => {
      let callee_u = strip_parens(callee)
      match callee_u.kind {
        Ident(parts) => {
          // User function, partial application, or imported std transform in scope takes precedence.
          let resolved_transform : String? = match
            self.resolve_env_lookup(ctx.env, parts, callee_u.span) {
            Ok(Some(User(Func(bid, fname, pos_p, named_p, ret_ty, body, fenv)))) =>
              return self.call_user_func_relation(
                bid,
                fname,
                pos_p,
                named_p,
                ret_ty,
                body,
                fenv,
                fenv,
                args,
                named_args,
                None,
                ctx,
                unwrapped.span,
              )
            Ok(Some(User(Var(_, _, _, Let, _, _))))
            | Ok(Some(User(Param(_)))) =>
              match self.resolve_callable(callee_u, ctx, NoShadow) {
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
                  return self.call_user_func_relation(
                    bid,
                    fname,
                    pos_p,
                    named_p,
                    ret_ty,
                    body,
                    decl_env,
                    bound_env,
                    args,
                    named_args,
                    None,
                    ctx,
                    unwrapped.span,
                  )
                Ok(Some(StdTransformPartial(tr, bound_pos, bound_named))) =>
                  return self.start_std_transform_partial(
                    tr,
                    bound_pos,
                    bound_named,
                    args,
                    named_args,
                    ctx,
                    unwrapped.span,
                  )
                Ok(_) => None
                Err(e) => return Err(e)
              }
            Ok(Some(User(TypeDef(_, _, _, _, _)))) | Ok(Some(StdType(_))) =>
              return Err(
                SemanticError::new(
                  InvalidArgument,
                  "type `\{join_parts(parts)}` cannot be called as a relation producer",
                  callee_u.span,
                ),
              )
            Ok(Some(StdTransform(tr))) => Some(tr)
            Ok(Some(_)) => None
            Ok(None) => lookup_transform_name(parts)
            Err(e) => return Err(e)
          }
          match resolved_transform {
            Some("from") => {
              if !named_args.is_empty() {
                return Err(
                  SemanticError::new(
                    UnknownNamedArg,
                    "`from` does not accept named argument `\{named_args[0].name}`",
                    named_args[0].span,
                  ),
                )
              }
              if args.length() != 1 {
                return Err(
                  SemanticError::new(
                    InvalidArity,
                    "`from` expects 1 argument, got \{args.length()}",
                    unwrapped.span,
                  ),
                )
              }
              let (tref, frame, scope) = match
                self.resolve_relation_arg(args[0], ctx, false) {
                Ok(pair) => pair
                Err(e) => return Err(e)
              }
              return Ok({
                transforms: [From(tref)],
                frame,
                scope,
                in_window: false,
                sort_mutated_in_window: false,
                sql_sort: [],
                window_entry_sql_sort: [],
                reset_window_sort_anchor: false,
              })
            }
            Some("from_text") =>
              return self.resolve_from_text_pipeline(
                args,
                named_args,
                ctx,
                unwrapped.span,
              )
            Some("read_csv" | "read_parquet" | "read_json" as tr_name) =>
              return self.resolve_read_file_pipeline(
                tr_name,
                args,
                named_args,
                ctx,
                unwrapped.span,
              )
            Some(other) =>
              return Err(
                SemanticError::new(
                  InvalidTransform,
                  "transform `\{other}` cannot start a query pipeline; start with `from <table>`",
                  unwrapped.span,
                ),
              )
            None =>
              return Err(
                SemanticError::new(
                  InvalidTransform,
                  "unknown relation producer `\{join_parts(parts)}` at start of pipeline",
                  callee_u.span,
                ),
              )
          }
        }
        Func(pos_p, named_p, ret_ty, body) =>
          self.call_user_func_relation(
            -1,
            "<lambda>",
            pos_p,
            named_p,
            ret_ty,
            body,
            ctx.env,
            ctx.env,
            args,
            named_args,
            None,
            ctx,
            unwrapped.span,
          )
        FuncCall(_, _, _) =>
          match self.resolve_callable(callee_u, ctx, NoShadow) {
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
              self.call_user_func_relation(
                bid,
                fname,
                pos_p,
                named_p,
                ret_ty,
                body,
                decl_env,
                bound_env,
                args,
                named_args,
                None,
                ctx,
                unwrapped.span,
              )
            Ok(Some(StdTransformPartial(tr, bound_pos, bound_named))) =>
              self.start_std_transform_partial(
                tr,
                bound_pos,
                bound_named,
                args,
                named_args,
                ctx,
                unwrapped.span,
              )
            Ok(_) =>
              Err(
                SemanticError::new(
                  InvalidTransform,
                  "pipeline must start with `from` or a relation",
                  unwrapped.span,
                ),
              )
            Err(e) => Err(e)
          }
        _ =>
          Err(
            SemanticError::new(
              InvalidTransform,
              "pipeline must start with `from` or a relation",
              unwrapped.span,
            ),
          )
      }
    }
    Ident(parts) =>
      match self.resolve_env_lookup(ctx.env, parts, unwrapped.span) {
        Ok(Some(User(CurrentRelation))) =>
          Err(
            SemanticError::new(
              InvalidTransform,
              "internal relation binding used without active pipeline",
              unwrapped.span,
            ),
          )
        Ok(Some(User(Var(bid, "main", _, _, _, _)))) if ctx.active_vars.contains(
            bid,
          ) =>
          Err(
            SemanticError::new(
              RecursionDetected,
              "cyclic relation reference to `main`",
              unwrapped.span,
            ),
          )
        Ok(Some(User(Var(_, _, _, _, _, _)))) => {
          let (tref, frame, scope) = match
            self.resolve_relation_arg(unwrapped, ctx, false) {
            Ok(pair) => pair
            Err(e) => return Err(e)
          }
          Ok({
            transforms: [From(tref)],
            frame,
            scope,
            in_window: false,
            sort_mutated_in_window: false,
            sql_sort: [],
            window_entry_sql_sort: [],
            reset_window_sort_anchor: false,
          })
        }
        Ok(Some(User(Param(bound)))) => {
          match self.enter_eval_depth(unwrapped.span) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
          let bound_ctx : EvalCtx = {
            env: bound.env,
            active_calls: bound.active_calls,
            active_vars: bound.active_vars,
          }
          let res = self.resolve_pipeline_state(bound.expr, bound_ctx, None)
          self.leave_eval_depth()
          res
        }
        Ok(Some(User(Func(bid, fname, pos_p, named_p, ret_ty, body, fenv)))) =>
          self.call_user_func_relation(
            bid,
            fname,
            pos_p,
            named_p,
            ret_ty,
            body,
            fenv,
            fenv,
            [],
            [],
            None,
            ctx,
            unwrapped.span,
          )
        Ok(Some(User(TypeDef(_, _, _, _, _)))) | Ok(Some(StdType(_))) =>
          Err(
            SemanticError::new(
              InvalidArgument,
              "type `\{join_parts(parts)}` cannot be used as a relation",
              unwrapped.span,
            ),
          )
        Err(e) => Err(e)
        _ =>
          Err(
            SemanticError::new(
              InvalidTransform,
              "pipeline must start with `from`, found `\{join_parts(parts)}`",
              unwrapped.span,
              hint="write `from \{join_parts(parts)}` to query an external table",
            ),
          )
      }
    Array(rows) if !rows.is_empty() && strip_parens(rows[0]).kind is Tuple(_) => {
      let (tref, frame, scope) = match
        self.resolve_relation_arg(unwrapped, ctx, false) {
        Ok(pair) => pair
        Err(e) => return Err(e)
      }
      Ok({
        transforms: [From(tref)],
        frame,
        scope,
        in_window: false,
        sort_mutated_in_window: false,
        sql_sort: [],
        window_entry_sql_sort: [],
        reset_window_sort_anchor: false,
      })
    }
    _ =>
      Err(
        SemanticError::new(
          InvalidTransform,
          "pipeline must start with `from` or a relation expression",
          unwrapped.span,
        ),
      )
  }
}

///|
/// Apply a single subsequent stage to an active `PipelineState`.
fn Resolver::apply_pipeline_stage(
  self : Resolver,
  state : PipelineState,
  stage : @syntax.Expr,
  ctx : EvalCtx,
) -> Result[PipelineState, SemanticError] {
  // Iteratively unwind `let` variable and parameter alias chains without growing
  // the host call stack, preserving distinct `Let` vs `Param` context semantics.
  let mut cur_stage = strip_parens(stage)
  let mut cur_ctx = ctx
  let mut active_vars_copied = false
  while true {
    match cur_stage.kind {
      Ident(parts) =>
        match self.resolve_env_lookup(cur_ctx.env, parts, cur_stage.span) {
          Ok(Some(User(Var(bid, vname, vexpr, Let, venv, _)))) => {
            if cur_ctx.active_vars.contains(bid) {
              return Err(
                SemanticError::new(
                  RecursionDetected,
                  "cyclic variable expansion detected for `\{vname}`",
                  cur_stage.span,
                ),
              )
            }
            match self.step(cur_stage.span) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
            let next_vars = if active_vars_copied {
              cur_ctx.active_vars
            } else {
              active_vars_copied = true
              cur_ctx.active_vars.copy()
            }
            next_vars.push(bid)
            cur_ctx = {
              env: venv,
              active_calls: cur_ctx.active_calls,
              active_vars: next_vars,
            }
            cur_stage = strip_parens(vexpr)
            continue
          }
          Ok(Some(User(Param(bound)))) => {
            match self.step(cur_stage.span) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
            cur_ctx = {
              env: bound.env,
              active_calls: bound.active_calls,
              active_vars: bound.active_vars,
            }
            active_vars_copied = false
            cur_stage = strip_parens(bound.expr)
            continue
          }
          Err(e) => return Err(e)
          _ => break
        }
      _ => break
    }
  }
  let unwrapped = cur_stage
  let ctx = cur_ctx
  match unwrapped.kind {
    Pipeline(sub_stages) => {
      match self.enter_eval_depth(unwrapped.span) {
        Ok(_) => ()
        Err(e) => return Err(e)
      }
      let mut cur = state
      let mut err_out : SemanticError? = None
      for s in sub_stages {
        match self.apply_pipeline_stage(cur, s, ctx) {
          Ok(next) => cur = next
          Err(e) => {
            err_out = Some(e)
            break
          }
        }
      }
      self.leave_eval_depth()
      match err_out {
        Some(e) => Err(e)
        None => Ok(cur)
      }
    }
    Ident(parts) =>
      match self.resolve_env_lookup(ctx.env, parts, unwrapped.span) {
        Ok(Some(User(Func(bid, fname, pos_p, named_p, ret_ty, body, fenv)))) =>
          self.call_user_func_relation(
            bid,
            fname,
            pos_p,
            named_p,
            ret_ty,
            body,
            fenv,
            fenv,
            [],
            [],
            Some(state),
            ctx,
            unwrapped.span,
          )
        Ok(Some(User(TypeDef(_, _, _, _, _)))) | Ok(Some(StdType(_))) =>
          Err(
            SemanticError::new(
              InvalidArgument,
              "type `\{join_parts(parts)}` cannot be used as a pipeline transform",
              unwrapped.span,
            ),
          )
        Ok(
          Some(
            StdTransform(
              "from"
              | "from_text"
              | "read_csv"
              | "read_parquet"
              | "read_json",
            ),
          ),
        ) =>
          Err(
            SemanticError::new(
              InvalidTransform,
              "`\{join_parts(parts)}` is only allowed at the beginning of a pipeline",
              unwrapped.span,
            ),
          )
        Err(e) => Err(e)
        _ =>
          match lookup_transform_name(parts) {
            Some(
              "from"
              | "from_text"
              | "read_csv"
              | "read_parquet"
              | "read_json",
            ) =>
              Err(
                SemanticError::new(
                  InvalidTransform,
                  "`\{join_parts(parts)}` is only allowed at the beginning of a pipeline",
                  unwrapped.span,
                ),
              )
            _ =>
              Err(
                SemanticError::new(
                  InvalidTransform,
                  "unknown pipeline transform `\{join_parts(parts)}`",
                  unwrapped.span,
                ),
              )
          }
      }
    FuncCall(callee, args, named_args) => {
      let callee_u = strip_parens(callee)
      match callee_u.kind {
        Ident(parts) => {
          // Check user-defined function, partially-applied callable, or imported std transform first.
          let resolved_transform : String? = match
            self.resolve_env_lookup(ctx.env, parts, callee_u.span) {
            Ok(Some(User(Func(bid, fname, pos_p, named_p, ret_ty, body, fenv)))) =>
              return self.call_user_func_relation(
                bid,
                fname,
                pos_p,
                named_p,
                ret_ty,
                body,
                fenv,
                fenv,
                args,
                named_args,
                Some(state),
                ctx,
                unwrapped.span,
              )
            Ok(Some(User(Var(_, _, _, Let, _, _))))
            | Ok(Some(User(Param(_)))) =>
              match
                self.resolve_callable(callee_u, ctx, SingleFrame(state.frame)) {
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
                  return self.call_user_func_relation(
                    bid,
                    fname,
                    pos_p,
                    named_p,
                    ret_ty,
                    body,
                    decl_env,
                    bound_env,
                    args,
                    named_args,
                    Some(state),
                    ctx,
                    unwrapped.span,
                  )
                Ok(Some(StdTransformPartial(tr, bound_pos, bound_named))) =>
                  return self.apply_std_transform_partial(
                    state,
                    tr,
                    bound_pos,
                    bound_named,
                    args,
                    named_args,
                    ctx,
                    unwrapped.span,
                  )
                Ok(_) => None
                Err(e) => return Err(e)
              }
            Ok(Some(User(TypeDef(_, _, _, _, _)))) | Ok(Some(StdType(_))) =>
              return Err(
                SemanticError::new(
                  InvalidArgument,
                  "type `\{join_parts(parts)}` cannot be called as a pipeline transform",
                  callee_u.span,
                ),
              )
            Ok(Some(StdTransform(tr))) => Some(tr)
            Ok(Some(_)) => None
            Ok(None) => lookup_transform_name(parts)
            Err(e) => return Err(e)
          }
          match resolved_transform {
            Some(tr) =>
              self.apply_std_transform(
                state,
                tr,
                args,
                named_args,
                ctx,
                unwrapped.span,
              )
            None =>
              Err(
                SemanticError::new(
                  InvalidTransform,
                  "unknown pipeline transform `\{join_parts(parts)}`",
                  callee_u.span,
                ),
              )
          }
        }
        Func(pos_p, named_p, ret_ty, body) =>
          self.call_user_func_relation(
            -1,
            "<lambda>",
            pos_p,
            named_p,
            ret_ty,
            body,
            ctx.env,
            ctx.env,
            args,
            named_args,
            Some(state),
            ctx,
            unwrapped.span,
          )
        FuncCall(_, _, _) =>
          match self.resolve_callable(callee_u, ctx, SingleFrame(state.frame)) {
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
              self.call_user_func_relation(
                bid,
                fname,
                pos_p,
                named_p,
                ret_ty,
                body,
                decl_env,
                bound_env,
                args,
                named_args,
                Some(state),
                ctx,
                unwrapped.span,
              )
            Ok(Some(StdTransformPartial(tr, bound_pos, bound_named))) =>
              self.apply_std_transform_partial(
                state,
                tr,
                bound_pos,
                bound_named,
                args,
                named_args,
                ctx,
                unwrapped.span,
              )
            Ok(_) =>
              Err(
                SemanticError::new(
                  InvalidTransform,
                  "invalid pipeline stage; expected a transform or function",
                  unwrapped.span,
                ),
              )
            Err(e) => Err(e)
          }
        _ =>
          Err(
            SemanticError::new(
              InvalidTransform,
              "invalid pipeline stage; expected a transform or function",
              unwrapped.span,
            ),
          )
      }
    }
    _ =>
      Err(
        SemanticError::new(
          InvalidTransform,
          "invalid pipeline stage; expected a transform or function",
          unwrapped.span,
        ),
      )
  }
}

///|
/// Dispatch a built-in relational transform stage onto an active `PipelineState`.
fn Resolver::apply_std_transform(
  self : Resolver,
  state : PipelineState,
  tr : String,
  args : Array[@syntax.Expr],
  named_args : Array[@syntax.NamedArg],
  ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[PipelineState, SemanticError] {
  match tr {
    "from" =>
      Err(
        SemanticError::new(
          InvalidTransform,
          "`from` is only allowed at the beginning of a pipeline",
          span,
        ),
      )
    "from_text" | "read_csv" | "read_parquet" | "read_json" =>
      Err(
        SemanticError::new(
          InvalidTransform,
          "`\{tr}` is only allowed at the beginning of a pipeline",
          span,
        ),
      )
    "filter" => self.apply_filter(state, args, named_args, ctx, span)
    "derive" => self.apply_derive(state, args, named_args, ctx, span)
    "select" => self.apply_select(state, args, named_args, ctx, span)
    "sort" => self.apply_sort(state, args, named_args, ctx, span)
    "take" => self.apply_take(state, args, named_args, ctx, span)
    "group" => self.apply_group(state, args, named_args, ctx, span)
    "aggregate" => self.apply_aggregate(state, args, named_args, ctx, span)
    "window" => self.apply_window(state, args, named_args, ctx, span)
    "join" => self.apply_join(state, args, named_args, ctx, span)
    "append" => self.apply_set_op(state, Append, args, named_args, ctx, span)
    "remove" => self.apply_set_op(state, Remove, args, named_args, ctx, span)
    "intersect" =>
      self.apply_set_op(state, Intersect, args, named_args, ctx, span)
    "loop" => self.apply_loop(state, args, named_args, ctx, span)
    _ =>
      Err(
        SemanticError::new(
          InvalidTransform,
          "unknown pipeline transform `\{tr}`",
          span,
        ),
      )
  }
}

///|
/// Package lazily bound positional and named arguments of a partially-applied built-in
/// transform into a fresh child `EvalCtx` using collision-free synthetic `Param` keys
/// so every transform preserves each argument's original lexical environment while
/// deferring relation-frame column resolution until application time.
fn merge_partial_transform_args(
  bound_pos : Array[BoundExpr],
  bound_named : Array[BoundNamedArg],
  caller_args : Array[@syntax.Expr],
  caller_named : Array[@syntax.NamedArg],
  caller_ctx : EvalCtx,
) -> (Array[@syntax.Expr], Array[@syntax.NamedArg], EvalCtx) {
  if bound_pos.is_empty() && bound_named.is_empty() {
    return (caller_args, caller_named, caller_ctx)
  }
  let merged_env = Env::new(Some(caller_ctx.env))
  let all_args : Array[@syntax.Expr] = []
  for i in 0..<bound_pos.length() {
    let key = "\u{0}parg_\{i}"
    merged_env.bindings.set(key, Param(bound_pos[i]))
    all_args.push({ kind: Ident([key]), span: bound_pos[i].expr.span, })
  }
  for a in caller_args {
    all_args.push(a)
  }
  let all_named : Array[@syntax.NamedArg] = []
  for i in 0..<bound_named.length() {
    let bna = bound_named[i]
    let key = "\u{0}narg_\{i}"
    merged_env.bindings.set(
      key,
      Param({
        expr: bna.expr,
        env: bna.ctx.env,
        active_calls: bna.ctx.active_calls,
        active_vars: bna.ctx.active_vars,
      }),
    )
    all_named.push({
      name: bna.name,
      value: { kind: Ident([key]), span: bna.expr.span, },
      span: bna.span,
    })
  }
  for na in caller_named {
    all_named.push(na)
  }
  let merged_ctx : EvalCtx = {
    env: merged_env,
    active_calls: caller_ctx.active_calls,
    active_vars: caller_ctx.active_vars,
  }
  (all_args, all_named, merged_ctx)
}

///|
fn Resolver::apply_std_transform_partial(
  self : Resolver,
  state : PipelineState,
  tr : String,
  bound_pos : Array[BoundExpr],
  bound_named : Array[BoundNamedArg],
  caller_args : Array[@syntax.Expr],
  caller_named : Array[@syntax.NamedArg],
  caller_ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[PipelineState, SemanticError] {
  let (all_args, all_named, merged_ctx) = merge_partial_transform_args(
    bound_pos, bound_named, caller_args, caller_named, caller_ctx,
  )
  self.apply_std_transform(state, tr, all_args, all_named, merged_ctx, span)
}

///|
fn Resolver::start_std_transform_partial(
  self : Resolver,
  tr : String,
  bound_pos : Array[BoundExpr],
  bound_named : Array[BoundNamedArg],
  caller_args : Array[@syntax.Expr],
  caller_named : Array[@syntax.NamedArg],
  caller_ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[PipelineState, SemanticError] {
  let (all_args, all_named, merged_ctx) = merge_partial_transform_args(
    bound_pos, bound_named, caller_args, caller_named, caller_ctx,
  )
  match tr {
    "from" => {
      if !all_named.is_empty() {
        return Err(
          SemanticError::new(
            UnknownNamedArg,
            "`from` does not accept named argument `\{all_named[0].name}`",
            all_named[0].span,
          ),
        )
      }
      if all_args.length() != 1 {
        return Err(
          SemanticError::new(
            InvalidArity,
            "`from` expects 1 argument, got \{all_args.length()}",
            span,
          ),
        )
      }
      let (tref, frame, scope) = match
        self.resolve_relation_arg(all_args[0], merged_ctx, false) {
        Ok(pair) => pair
        Err(e) => return Err(e)
      }
      Ok({
        transforms: [From(tref)],
        frame,
        scope,
        in_window: false,
        sort_mutated_in_window: false,
        sql_sort: [],
        window_entry_sql_sort: [],
        reset_window_sort_anchor: false,
      })
    }
    "from_text" =>
      self.resolve_from_text_pipeline(all_args, all_named, merged_ctx, span)
    "read_csv" | "read_parquet" | "read_json" =>
      self.resolve_read_file_pipeline(tr, all_args, all_named, merged_ctx, span)
    other =>
      Err(
        SemanticError::new(
          InvalidTransform,
          "transform `\{other}` cannot start a query pipeline; start with `from <table>`",
          span,
        ),
      )
  }
}

///|
/// Resolve a relation argument accepted by `from`, `join`, `append`, `remove`, and `intersect`:
/// - `table` / `schema.table` (external table)
/// - `alias = <relation>`
/// - `let` / `into` cached relation (lazily resolved once; multi-ref sets `prefer_cte = true`)
/// - `(sub-pipeline)`
/// - `[{col = val, ...}, ...]` inline table literal
/// - `s"SELECT ..."` SQL relation
fn Resolver::resolve_relation_arg(
  self : Resolver,
  arg : @syntax.Expr,
  ctx : EvalCtx,
  prefer_cte_subquery : Bool,
) -> Result[(@rq.TableRef, Frame, RelationScope), SemanticError] {
  self.resolve_relation_arg_with_alias(arg, ctx, prefer_cte_subquery, None)
}

///|
fn Resolver::resolve_relation_arg_with_alias(
  self : Resolver,
  arg : @syntax.Expr,
  ctx : EvalCtx,
  prefer_cte_subquery : Bool,
  alias_override : String?,
) -> Result[(@rq.TableRef, Frame, RelationScope), SemanticError] {
  let unwrapped = strip_parens(arg)
  let (inner_alias, target_expr) : (String?, @syntax.Expr) = match
    unwrapped.kind {
    Assign(name, rhs) => (Some(name), strip_parens(rhs))
    _ => (None, unwrapped)
  }
  let alias_name = match alias_override {
    Some(_) => alias_override
    None => inner_alias
  }
  match target_expr.kind {
    Ident(parts) => {
      let resolved = match
        self.resolve_env_lookup(ctx.env, parts, target_expr.span) {
        // A table reference to the active entry resolves to a database table.
        // This also covers sources referenced through another relation binding.
        Ok(Some(User(Var(bid, "main", _, _, _, _)))) if ctx.active_vars.contains(
            bid,
          ) => None
        Ok(other) => other
        Err(e) => return Err(e)
      }
      match resolved {
        Some(User(Var(bid, vname, vexpr, _, venv, vspan))) => {
          if ctx.active_vars.contains(bid) {
            return Err(
              SemanticError::new(
                RecursionDetected,
                "cyclic table reference detected for `\{vname}`",
                target_expr.span,
              ),
            )
          }
          let tid = match self.cached_tables.get(bid) {
            Some(existing_tid) => {
              // Referenced multiple times -> ensure CTE materialization.
              let prev = self.tables[existing_tid]
              self.tables[existing_tid] = {
                id: prev.id,
                name: prev.name,
                relation: prev.relation,
                prefer_cte: true,
              }
              existing_tid
            }
            None => {
              let next_vars = ctx.active_vars.copy()
              next_vars.push(bid)
              let var_ctx : EvalCtx = {
                env: venv,
                active_calls: ctx.active_calls,
                active_vars: next_vars,
              }
              let (rel, rel_export) = match
                self.resolve_relation_expr_with_export(vexpr, var_ctx) {
                Ok(pair) => pair
                Err(e) => return Err(e)
              }
              let new_tid = match
                self.register_table(Some(vname), rel, true, vspan) {
                Ok(t) => t
                Err(e) => return Err(e)
              }
              self.relation_exports.set(new_tid, rel_export)
              self.cached_tables.set(bid, new_tid)
              new_tid
            }
          }
          self.instantiate_table_ref(tid, alias_name, target_expr.span)
        }
        Some(User(Param(bound))) => {
          match self.step(target_expr.span) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
          let bound_ctx : EvalCtx = {
            env: bound.env,
            active_calls: bound.active_calls,
            active_vars: bound.active_vars,
          }
          self.resolve_relation_arg_with_alias(
            bound.expr,
            bound_ctx,
            prefer_cte_subquery,
            alias_name,
          )
        }
        Some(User(Func(_, _, _, _, _, _, _))) =>
          Err(
            SemanticError::new(
              InvalidArgument,
              "function `\{join_parts(parts)}` cannot be used directly as a table without arguments",
              target_expr.span,
            ),
          )
        Some(User(CurrentRelation)) =>
          Err(
            SemanticError::new(
              InvalidTransform,
              "current relation cannot be used inside `from`",
              target_expr.span,
            ),
          )
        Some(User(TypeDef(_, _, _, _, _))) | Some(StdType(_)) =>
          Err(
            SemanticError::new(
              InvalidArgument,
              "type `\{join_parts(parts)}` cannot be used as a table",
              target_expr.span,
            ),
          )
        Some(Module(_)) | Some(StdModule(_)) =>
          Err(
            SemanticError::new(
              InvalidArgument,
              "module `\{join_parts(parts)}` cannot be used as a table",
              target_expr.span,
            ),
          )
        Some(StdBuiltin(_))
        | Some(StdTransform(_))
        | Some(StdCast)
        | Some(User(Import(_, _, _, _))) =>
          Err(
            SemanticError::new(
              InvalidArgument,
              "`\{join_parts(parts)}` cannot be used as a table",
              target_expr.span,
            ),
          )
        None => {
          if parts.is_empty() || parts.contains("*") {
            return Err(
              SemanticError::new(
                InvalidArgument,
                "invalid table name `\{join_parts(parts)}`",
                target_expr.span,
              ),
            )
          }
          let tid = match
            self.get_or_create_extern_table(parts, target_expr.span) {
            Ok(t) => t
            Err(e) => return Err(e)
          }
          self.instantiate_table_ref(tid, alias_name, target_expr.span)
        }
      }
    }
    Array(rows) => {
      let rel = match self.resolve_inline_table(rows, ctx, target_expr.span) {
        Ok(r) => r
        Err(e) => return Err(e)
      }
      let tid = match
        self.register_table(
          alias_name,
          rel,
          prefer_cte_subquery,
          target_expr.span,
        ) {
        Ok(t) => t
        Err(e) => return Err(e)
      }
      self.instantiate_table_ref(tid, alias_name, target_expr.span)
    }
    SString(items) => {
      let parts = match
        self.lower_interp_items(
          items,
          Frame::empty(),
          RelationScope::empty(),
          [],
          PureScalar,
          ctx,
          false,
        ) {
        Ok(p) => p
        Err(e) => return Err(e)
      }
      let rel : @rq.Relation = {
        kind: SString(parts),
        columns: [Wildcard],
        span: target_expr.span,
      }
      let tid = match
        self.register_table(
          alias_name,
          rel,
          prefer_cte_subquery,
          target_expr.span,
        ) {
        Ok(t) => t
        Err(e) => return Err(e)
      }
      self.instantiate_table_ref(tid, alias_name, target_expr.span)
    }
    Pipeline(st) => {
      if st.length() == 2 {
        match self.match_piped_from_text_stage(st[0], st[1], ctx) {
          Ok(Some((named_args, ft_span))) => {
            let rel = match
              self.resolve_from_text([st[0]], named_args, ctx, ft_span) {
              Ok(r) => r
              Err(e) => return Err(e)
            }
            let tid = match
              self.register_table(
                alias_name,
                rel,
                prefer_cte_subquery,
                target_expr.span,
              ) {
              Ok(t) => t
              Err(e) => return Err(e)
            }
            return self.instantiate_table_ref(tid, alias_name, target_expr.span)
          }
          Ok(None) =>
            match self.match_piped_read_file_stage(st[0], st[1], ctx) {
              Ok(Some((tr_name, named_args, rf_span))) => {
                let rel = match
                  self.resolve_read_file(
                    tr_name,
                    [st[0]],
                    named_args,
                    ctx,
                    rf_span,
                  ) {
                  Ok(r) => r
                  Err(e) => return Err(e)
                }
                let tid = match
                  self.register_table(alias_name, rel, true, target_expr.span) {
                  Ok(t) => t
                  Err(e) => return Err(e)
                }
                return self.instantiate_table_ref(
                  tid,
                  alias_name,
                  target_expr.span,
                )
              }
              Ok(None) => ()
              Err(e) => return Err(e)
            }
          Err(e) => return Err(e)
        }
      }
      let (rel, rel_export) = match
        self.resolve_relation_expr_with_export(target_expr, ctx) {
        Ok(pair) => pair
        Err(e) => return Err(e)
      }
      let tid = match
        self.register_table(alias_name, rel, true, target_expr.span) {
        Ok(t) => t
        Err(e) => return Err(e)
      }
      self.relation_exports.set(tid, rel_export)
      self.instantiate_table_ref(tid, alias_name, target_expr.span)
    }
    FuncCall(callee, args, named_args) => {
      let callee_u = strip_parens(callee)
      let direct_rel_tr : String? = match callee_u.kind {
        Ident(parts) =>
          match self.resolve_env_lookup(ctx.env, parts, callee_u.span) {
            Ok(
              Some(
                StdTransform(
                  "from_text"
                  | "read_csv"
                  | "read_parquet"
                  | "read_json" as tr,
                ),
              ),
            ) => Some(tr)
            Ok(Some(_)) => None
            Ok(None) =>
              match lookup_transform_name(parts) {
                Some(
                  "from_text"
                  | "read_csv"
                  | "read_parquet"
                  | "read_json" as tr,
                ) => Some(tr)
                _ => None
              }
            Err(e) => return Err(e)
          }
        _ => None
      }
      match direct_rel_tr {
        Some("from_text") => {
          let rel = match
            self.resolve_from_text(args, named_args, ctx, target_expr.span) {
            Ok(r) => r
            Err(e) => return Err(e)
          }
          let tid = match
            self.register_table(
              alias_name,
              rel,
              prefer_cte_subquery,
              target_expr.span,
            ) {
            Ok(t) => t
            Err(e) => return Err(e)
          }
          return self.instantiate_table_ref(tid, alias_name, target_expr.span)
        }
        Some(tr_name) => {
          let rel = match
            self.resolve_read_file(
              tr_name,
              args,
              named_args,
              ctx,
              target_expr.span,
            ) {
            Ok(r) => r
            Err(e) => return Err(e)
          }
          let tid = match
            self.register_table(alias_name, rel, true, target_expr.span) {
            Ok(t) => t
            Err(e) => return Err(e)
          }
          return self.instantiate_table_ref(tid, alias_name, target_expr.span)
        }
        None => ()
      }
      let (rel, rel_export) = match
        self.resolve_relation_expr_with_export(target_expr, ctx) {
        Ok(pair) => pair
        Err(e) => return Err(e)
      }
      let tid = match
        self.register_table(alias_name, rel, true, target_expr.span) {
        Ok(t) => t
        Err(e) => return Err(e)
      }
      self.relation_exports.set(tid, rel_export)
      self.instantiate_table_ref(tid, alias_name, target_expr.span)
    }
    _ =>
      Err(
        SemanticError::new(
          InvalidArgument,
          "expected a table name, inline table literal `[{...}]`, s-string, or subquery",
          target_expr.span,
        ),
      )
  }
}

///|
/// Validate and lower an inline table literal `[{col = expr, ...}, ...]`.
fn Resolver::resolve_inline_table(
  self : Resolver,
  rows : Array[@syntax.Expr],
  ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[@rq.Relation, SemanticError] {
  if rows.is_empty() {
    return Err(
      SemanticError::new(
        InvalidInlineTable,
        "inline table literal cannot be empty",
        span,
        hint="provide at least one row such as `[{id = 1}]`",
      ),
    )
  }
  let col_names : Array[String] = []
  let col_index : Map[String, Int32] = Map([])
  let lowered_rows : Array[Array[@rq.Expr]] = []
  let empty_frame = Frame::empty()
  let dummy_transforms : Array[@rq.Transform] = []
  for row_idx in 0..<rows.length() {
    let row_expr = strip_parens(rows[row_idx])
    let items = match row_expr.kind {
      Tuple(it) => it
      _ =>
        return Err(
          SemanticError::new(
            InvalidInlineTable,
            "inline table row must be a record tuple `{col = value, ...}`",
            row_expr.span,
          ),
        )
    }
    if items.is_empty() {
      return Err(
        SemanticError::new(
          InvalidInlineTable,
          "inline table row cannot be empty `{}`",
          row_expr.span,
        ),
      )
    }
    if row_idx == 0 {
      let row_vals : Array[@rq.Expr] = []
      for item in items {
        match strip_parens(item).kind {
          Assign(col_name, val_expr) => {
            if col_index.contains(col_name) {
              return Err(
                SemanticError::new(
                  DuplicateColumn,
                  "duplicate column `\{col_name}` in inline table row",
                  item.span,
                ),
              )
            }
            let idx : Int32 = col_names.length()
            col_names.push(col_name)
            col_index.set(col_name, idx)
            let lowered = match
              self.lower_expr(
                val_expr,
                empty_frame,
                RelationScope::empty(),
                dummy_transforms,
                PureScalar,
                ctx,
              ) {
              Ok(l) => l
              Err(e) => return Err(e)
            }
            row_vals.push(lowered.expr)
          }
          _ =>
            return Err(
              SemanticError::new(
                InvalidInlineTable,
                "inline table fields must be named assignments `col = value`",
                item.span,
              ),
            )
        }
      }
      lowered_rows.push(row_vals)
    } else {
      if items.length() != col_names.length() {
        return Err(
          SemanticError::new(
            InvalidInlineTable,
            "inline table row \{row_idx + 1} has \{items.length()} column(s), expected \{col_names.length()}",
            row_expr.span,
          ),
        )
      }
      let row_map : Map[String, @rq.Expr] = Map([])
      for item in items {
        match strip_parens(item).kind {
          Assign(col_name, val_expr) => {
            if !col_index.contains(col_name) {
              return Err(
                SemanticError::new(
                  InvalidInlineTable,
                  "unexpected column `\{col_name}` in inline table row \{row_idx + 1}",
                  item.span,
                ),
              )
            }
            if row_map.contains(col_name) {
              return Err(
                SemanticError::new(
                  DuplicateColumn,
                  "duplicate column `\{col_name}` in inline table row \{row_idx + 1}",
                  item.span,
                ),
              )
            }
            let lowered = match
              self.lower_expr(
                val_expr,
                empty_frame,
                RelationScope::empty(),
                dummy_transforms,
                PureScalar,
                ctx,
              ) {
              Ok(l) => l
              Err(e) => return Err(e)
            }
            row_map.set(col_name, lowered.expr)
          }
          _ =>
            return Err(
              SemanticError::new(
                InvalidInlineTable,
                "inline table fields must be named assignments `col = value`",
                item.span,
              ),
            )
        }
      }
      let ordered : Array[@rq.Expr] = []
      for cname in col_names {
        match row_map.get(cname) {
          Some(v) => ordered.push(v)
          None =>
            return Err(
              SemanticError::new(
                InvalidInlineTable,
                "missing column `\{cname}` in inline table row \{row_idx + 1}",
                row_expr.span,
              ),
            )
        }
      }
      lowered_rows.push(ordered)
    }
  }
  let rel_cols : Array[@rq.RelationColumn] = []
  for cname in col_names {
    rel_cols.push(Single(Some(cname)))
  }
  Ok({ kind: Literal(col_names, lowered_rows), columns: rel_cols, span, })
}

///|
/// Recursively unwrap `Paren` wrappers and expand `Param(BoundExpr)` thunks so
/// structural transform arguments (`Tuple`, `Assign`, `Unary(Neg|Pos|Not)`, etc.)
/// passed through custom function parameters preserve both syntax and lexical scope.
fn Resolver::unwrap_syntax_arg(
  self : Resolver,
  expr : @syntax.Expr,
  ctx : EvalCtx,
) -> Result[(@syntax.Expr, EvalCtx), SemanticError] {
  let mut cur = strip_parens(expr)
  let mut cur_ctx = ctx
  while true {
    match cur.kind {
      Ident([single]) =>
        match cur_ctx.env.lookup([single]) {
          Some(Param(bound)) => {
            match self.step(cur.span) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
            cur = strip_parens(bound.expr)
            cur_ctx = {
              env: bound.env,
              active_calls: bound.active_calls,
              active_vars: bound.active_vars,
            }
          }
          _ => break
        }
      _ => break
    }
  }
  Ok((cur, cur_ctx))
}

///|
fn Resolver::extract_items_with_ctx(
  self : Resolver,
  arg : @syntax.Expr,
  ctx : EvalCtx,
) -> Result[Array[(@syntax.Expr, EvalCtx)], SemanticError] {
  let (u, u_ctx) = match self.unwrap_syntax_arg(arg, ctx) {
    Ok(pair) => pair
    Err(e) => return Err(e)
  }
  match u.kind {
    Tuple(items) => {
      let out : Array[(@syntax.Expr, EvalCtx)] = []
      for it in items {
        let pair = match self.unwrap_syntax_arg(it, u_ctx) {
          Ok(p) => p
          Err(e) => return Err(e)
        }
        out.push(pair)
      }
      Ok(out)
    }
    _ => Ok([(u, u_ctx)])
  }
}

///|
fn reject_named_args(
  transform_name : String,
  named_args : Array[@syntax.NamedArg],
) -> Result[Unit, SemanticError] {
  if !named_args.is_empty() {
    return Err(
      SemanticError::new(
        UnknownNamedArg,
        "`\{transform_name}` does not accept named argument `\{named_args[0].name}`",
        named_args[0].span,
      ),
    )
  }
  Ok(())
}

///|
/// `filter <cond>`
fn Resolver::apply_filter(
  self : Resolver,
  state : PipelineState,
  args : Array[@syntax.Expr],
  named_args : Array[@syntax.NamedArg],
  ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[PipelineState, SemanticError] {
  match reject_named_args("filter", named_args) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  if args.length() != 1 {
    return Err(
      SemanticError::new(
        InvalidArity,
        "`filter` expects 1 argument, got \{args.length()}",
        span,
      ),
    )
  }
  let lowered = match
    self.lower_expr(
      args[0],
      state.frame,
      state.scope,
      state.transforms,
      Row(true, false),
      ctx,
    ) {
    Ok(l) => l
    Err(e) => return Err(e)
  }
  state.transforms.push(Filter(lowered.expr))
  Ok(state)
}

///|
/// Look up a previously resolved wildcard column without creating a new cid.
fn Resolver::lookup_materialized_wildcard_column(
  self : Resolver,
  tref : Int32,
  wc_cid : Int32,
  name : String,
) -> Int32? {
  let cache = match self.wildcard_origins.get(wc_cid) {
    Some(Table(_, origin_tref)) => self.tref_col_cache.get(origin_tref)
    Some(SetOpWildcard(_, _, _) | LoopWildcard(_, _, _)) =>
      self.wildcard_col_cache.get(wc_cid)
    None => self.tref_col_cache.get(tref)
  }
  match cache {
    Some(cols) => cols.get(name)
    None => None
  }
}

///|
/// Resolve a derive-RHS lookup against the authoritative stage-entry snapshot.
/// A name with a schema-backed or user-authored stage-entry binding keeps that
/// final decision for the whole tuple. Names absent at stage entry (tuple-local
/// aliases or OPEN-wildcard inputs without schema certainty) retain the legacy
/// in-tuple wildcard materialization discovery rules.
fn Resolver::lookup_derive_input(
  self : Resolver,
  frame : Frame,
  name : String,
  lookup : FrameLookup,
) -> FrameLookup {
  match self.derive_stage {
    Some(stage) =>
      match stage.entry_bindings.get(name) {
        Some(entry) =>
          match entry {
            FoundSingle(cid, _, _) => {
              let binding = self.binding_for_cid(cid)
              if binding.schema_backed || binding.provenance is UserBinding {
                entry
              } else {
                self.discover_derive_wildcard_input(frame, name, entry)
              }
            }
            _ => entry
          }
        None => self.discover_derive_wildcard_input(frame, name, lookup)
      }
    None => lookup
  }
}

///|
/// Legacy schema-free / OPEN-wildcard discovery inside one derive tuple.
/// Once a wildcard physical column has been materialized earlier in the tuple,
/// a later unqualified or `this.col` read may resolve to that discovered input
/// and conflicting concrete cids are reported as ambiguous. Determined
/// schema-backed stage-entry bindings never enter this path.
fn Resolver::discover_derive_wildcard_input(
  self : Resolver,
  frame : Frame,
  name : String,
  lookup : FrameLookup,
) -> FrameLookup {
  let refs : Map[Int32, Bool] = match self.derive_stage {
    Some(stage) => stage.wildcard_refs
    None => return lookup
  }
  guard lookup is FoundSingle(cid, _, _) else { return lookup }
  let input_cid = self.open_group_keys.get(cid).unwrap_or(cid)
  let mut found : FrameLookup = if self.columns[input_cid].origin
    is Computed(_, _) {
    NotFound
  } else {
    lookup
  }
  for col in frame.columns {
    if col is All(table_alias, _, tref, wc) &&
      self.lookup_materialized_wildcard_column(tref, wc, name) is Some(input) &&
      refs.contains(input) {
      if found is FoundSingle(previous, _, _) &&
        self.open_group_keys.get(previous).unwrap_or(previous) != input {
        return Ambiguous(
          "column `\{name}` is ambiguous; qualify it with a table alias",
        )
      }
      found = FoundSingle(input, Some(name), table_alias)
    }
  }
  if found is NotFound {
    lookup
  } else {
    found
  }
}

///|
/// `derive { a = ..., b = a + 1 }`
/// Updates `Frame` from left to right, replacing matching `Single` columns
/// in-place and adding `Single` entries to shadow `All` wildcards.
///
/// Every RHS in the tuple evaluates under one immutable stage-entry binding
/// snapshot (`DeriveStage.entry_bindings`): a name already decided at stage
/// entry always keeps that value identity, regardless of origin kind or other
/// RHS side effects. Names absent at stage entry may be introduced by earlier
/// items in the same tuple (left-to-right chaining) or discovered from OPEN
/// wildcards under the existing compatibility rules.
fn Resolver::apply_derive(
  self : Resolver,
  state : PipelineState,
  args : Array[@syntax.Expr],
  named_args : Array[@syntax.NamedArg],
  ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[PipelineState, SemanticError] {
  match reject_named_args("derive", named_args) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  if args.length() != 1 {
    return Err(
      SemanticError::new(
        InvalidArity,
        "`derive` expects 1 argument, got \{args.length()}",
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
        "`derive` requires at least one column expression",
        args[0].span,
      ),
    )
  }
  let eval_frame = state.frame.clone()
  let entry_bindings : Map[String, FrameLookup] = Map([])
  for col in state.frame.columns {
    match col {
      Single(Some(name), _, _) =>
        if !entry_bindings.contains(name) {
          entry_bindings.set(
            name,
            self.lookup_unqualified_frame(state.frame, name),
          )
        }
      _ => ()
    }
  }
  let stage : DeriveStage = { entry_bindings, wildcard_refs: Map([]), }
  let saved_stage = self.derive_stage
  self.derive_stage = Some(stage)
  let result = self.apply_derive_items(state, items, eval_frame)
  self.derive_stage = saved_stage
  result
}

///|
fn Resolver::apply_derive_items(
  self : Resolver,
  state : PipelineState,
  items : Array[(@syntax.Expr, EvalCtx)],
  eval_frame : Frame,
) -> Result[PipelineState, SemanticError] {
  let seen_derive_aliases : Map[String, Bool] = Map([])
  for pair in items {
    let (item_u, item_ctx) = pair
    let (col_name, rhs) : (String?, @syntax.Expr) = match item_u.kind {
      Assign(name, val) => (Some(name), val)
      _ => (None, item_u)
    }
    if self.policy.strict_duplicate_aliases {
      match col_name {
        Some(n) => {
          if seen_derive_aliases.contains(n) {
            return Err(
              SemanticError::new(
                DuplicateColumn,
                "duplicate column alias `\{n}` in `derive`",
                item_u.span,
              ),
            )
          }
          seen_derive_aliases.set(n, true)
        }
        None => ()
      }
    }
    let lowered = match
      self.lower_expr(
        rhs,
        eval_frame,
        state.scope,
        state.transforms,
        Row(true, true),
        item_ctx,
      ) {
      Ok(l) => l
      Err(e) => return Err(e)
    }
    let compute_kind : @rq.ComputeKind = match lowered.atomic_window {
      Some(_) => Windowed
      None => Derived
    }
    let cid = match
      self.alloc_column(
        col_name,
        Computed(lowered.expr, compute_kind),
        item_u.span,
      ) {
      Ok(c) => c
      Err(e) => return Err(e)
    }
    state.transforms.push(
      Compute({
        id: cid,
        expr: lowered.expr,
        window: lowered.atomic_window,
        is_aggregation: false,
        name: col_name,
        span: item_u.span,
      }),
    )
    let stage_entry_existing = match col_name {
      Some(name) =>
        match self.derive_stage {
          Some(stage) => stage.entry_bindings.contains(name)
          None => false
        }
      None => false
    }
    let keep_input_visible = if stage_entry_existing {
      true
    } else {
      match col_name {
        Some(name) =>
          match self.lookup_unqualified_frame(eval_frame, name) {
            FoundSingle(old_cid, _, _) =>
              self.open_group_keys.contains(old_cid) ||
              !(self.columns[old_cid].origin is Computed(_, _))
            FoundWildcard(_, tref, wc_cid, _) =>
              match
                self.lookup_materialized_wildcard_column(tref, wc_cid, name) {
                Some(old_cid) =>
                  match self.derive_stage {
                    Some(stage) => stage.wildcard_refs.contains(old_cid)
                    None => false
                  }
                None => false
              }
            NotFound | Ambiguous(_) => false
          }
        None => false
      }
    }
    if !keep_input_visible {
      eval_frame.upsert_derived(col_name, cid)
    }
    self.set_field_binding(
      cid,
      self.user_binding_for_frame(state.frame.columns),
    )
    state.frame.upsert_derived(col_name, cid)
  }
  state.scope = self.reconcile_scope(state.frame, state.scope)
  Ok(state)
}

///|
/// How a projection slot entered the current `select` output:
/// passive wildcard expansion (which must faithfully carry existing relation
/// slots), direct reference, explicit assignment (user-authored override), or
/// another computed projection expression.
priv enum ProjectionOrigin {
  WildcardExpansion
  DirectReference
  ExplicitAssignment
  ComputedProjection
}

///|
/// Demote earlier conflicting `Single` entries in `new_cols` to anonymous (`None`)
/// when a later `select` item introduces `new_name` with `new_tbl_alias`.
/// Conflicts occur when `old_name == new_name` and either table alias is `None` or
/// both table aliases match (preserving distinct multi-table qualified selections
/// such as `select { e.name, d.name }`).
///
/// Passive wildcard-to-wildcard collisions keep both named slots: both entries
/// are packed from the same logical relation view and neither is a user-authored
/// override. Strict duplicate policy still rejects them before this decision.
fn Resolver::demote_conflicting_select_cols(
  self : Resolver,
  new_cols : Array[FrameColumn],
  origins : Array[ProjectionOrigin],
  local_computes : Map[Int32, Int32],
  transforms : Array[@rq.Transform],
  new_name : String,
  new_tbl_alias : String?,
  skip_cid : Int32?,
  incoming_origin : ProjectionOrigin,
  span : @syntax.Span,
) -> Result[Unit, SemanticError] {
  for i in 0..<new_cols.length() {
    match new_cols[i] {
      Single(Some(old_name), old_cid, old_tbl_alias) if old_name == new_name &&
        skip_cid != Some(old_cid) &&
        (
          old_tbl_alias == new_tbl_alias ||
          old_tbl_alias is None ||
          new_tbl_alias is None
        ) => {
        if self.policy.strict_duplicate_aliases {
          return Err(
            SemanticError::new(
              DuplicateColumn,
              "duplicate column name `\{new_name}` in `select`",
              span,
            ),
          )
        }
        let passive_wildcard_pair = if i >= 0 && i < origins.length() {
          match (origins[i], incoming_origin) {
            (WildcardExpansion, WildcardExpansion) => true
            (WildcardExpansion, _)
            | (DirectReference, _)
            | (ExplicitAssignment, _)
            | (ComputedProjection, _) => false
          }
        } else {
          false
        }
        if !passive_wildcard_pair {
          let keep_both = match skip_cid {
            Some(incoming) => self.same_table_ref_source(old_cid, incoming)
            None => false
          }
          if !keep_both {
            match local_computes.get(old_cid) {
              Some(tr_idx) => {
                match transforms[tr_idx] {
                  Compute(c) =>
                    transforms[tr_idx] = Compute({ ..c, name: None, })
                  _ => ()
                }
                let prev_meta = self.columns[old_cid]
                self.columns[old_cid] = { ..prev_meta, name: None, }
                new_cols[i] = Single(None, old_cid, None)
              }
              None => {
                let anon_expr : @rq.Expr = { kind: ColumnRef(old_cid), span, }
                let anon_cid = match
                  self.alloc_column(None, Computed(anon_expr, Derived), span) {
                  Ok(c) => c
                  Err(e) => return Err(e)
                }
                self.set_field_binding(anon_cid, self.binding_for_cid(old_cid))
                let tr_idx = transforms.length()
                transforms.push(
                  Compute({
                    id: anon_cid,
                    expr: anon_expr,
                    window: None,
                    is_aggregation: false,
                    name: None,
                    span,
                  }),
                )
                local_computes.set(anon_cid, tr_idx)
                new_cols[i] = Single(None, anon_cid, None)
              }
            }
          }
        }
      }
      _ => ()
    }
  }
  Ok(())
}

///|
/// `select { ... }`, `select col`, `select *`, `select alias.*`, and `select !{ ... }`.
fn Resolver::apply_select(
  self : Resolver,
  state : PipelineState,
  args : Array[@syntax.Expr],
  named_args : Array[@syntax.NamedArg],
  ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[PipelineState, SemanticError] {
  match reject_named_args("select", named_args) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  if args.length() != 1 {
    return Err(
      SemanticError::new(
        InvalidArity,
        "`select` expects 1 argument, got \{args.length()}",
        span,
      ),
    )
  }
  let (arg_u, arg_ctx) = match self.unwrap_syntax_arg(args[0], ctx) {
    Ok(pair) => pair
    Err(e) => return Err(e)
  }
  // Exclusion form: `select !{a, b}` or `select !a`
  match arg_u.kind {
    Unary(Not, inner) =>
      return self.apply_select_exclude(state, inner, arg_ctx, span)
    _ => ()
  }
  let items = match self.extract_items_with_ctx(arg_u, arg_ctx) {
    Ok(it) => it
    Err(e) => return Err(e)
  }
  if items.is_empty() {
    return Err(
      SemanticError::new(
        InvalidArgument,
        "`select` requires at least one column",
        arg_u.span,
      ),
    )
  }
  let input_frame = state.frame
  let input_scope = state.scope
  let new_cols : Array[FrameColumn] = []
  let projection_origins : Array[ProjectionOrigin] = []
  let local_computes : Map[Int32, Int32] = Map([])
  let held : Map[Int32, Array[Int32]] = Map([])
  let blocked_names : Array[String] = []
  let add_allowed_for_qid = fn(q : QualifierBinding) -> Unit {
    if q.state is Active {
      for idx in q.allowed {
        let mut skip = false
        if idx >= 0 && idx < q.original.length() {
          match q.original[idx] {
            SourceField(Some(n), _, _, _) =>
              if blocked_names.contains(n) {
                skip = true
              }
            _ => ()
          }
        }
        if !skip {
          match held.get(q.id.raw) {
            Some(existing) =>
              if !existing.contains(idx) {
                let next = existing.copy()
                next.push(idx)
                held.set(q.id.raw, next)
              }
            None => held.set(q.id.raw, [idx])
          }
        }
      }
    }
  }
  let add_one_slot = fn(qid : Int32, idx : Int32) -> Unit {
    match held.get(qid) {
      Some(existing) =>
        if !existing.contains(idx) {
          let next = existing.copy()
          next.push(idx)
          held.set(qid, next)
        }
      None => held.set(qid, [idx])
    }
  }
  let match_bindings_for_alias = fn(
    alias_name : String,
  ) -> Array[QualifierBinding] {
    input_scope.qualifiers_for_alias(alias_name)
  }
  let append_wildcard_col = fn(
    fc : FrameColumn,
    wspan : @syntax.Span,
  ) -> Result[Unit, SemanticError] {
    match self.step(wspan) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
    match fc {
      Single(col_name_opt, cid, tbl_alias) => {
        // Symmetric same-source deduplication for closed columns expanded via `*` / `alias.*`
        // (matching `Ident` selection and `prqlc 0.13.14`).
        let mut already_selected = false
        for existing in new_cols {
          match existing {
            Single(_, existing_cid, _) if existing_cid == cid => {
              already_selected = true
              break
            }
            _ => ()
          }
        }
        if already_selected {
          if self.policy.strict_duplicate_aliases {
            let dup_label = match col_name_opt {
              Some(n) => n
              None =>
                match self.columns[cid].name {
                  Some(n) => n
                  None => "*"
                }
            }
            return Err(
              SemanticError::new(
                DuplicateColumn,
                "duplicate column name `\{dup_label}` in `select`",
                wspan,
              ),
            )
          }
          return Ok(())
        }
        match col_name_opt {
          Some(col_name) =>
            match
              self.demote_conflicting_select_cols(
                new_cols,
                projection_origins,
                local_computes,
                state.transforms,
                col_name,
                tbl_alias,
                Some(cid),
                WildcardExpansion,
                wspan,
              ) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
          None => ()
        }
        new_cols.push(fc)
        projection_origins.push(WildcardExpansion)
        Ok(())
      }
      All(all_alias, _, tref_id, wc_cid) => {
        if self.policy.strict_duplicate_aliases {
          for existing in new_cols {
            match existing {
              All(_, _, existing_tref_id, existing_wc_cid) if existing_tref_id ==
                tref_id &&
                existing_wc_cid == wc_cid => {
                let dup_label = match all_alias {
                  Some(a) => "\{a}.*"
                  None => "*"
                }
                return Err(
                  SemanticError::new(
                    DuplicateColumn,
                    "duplicate wildcard `\{dup_label}` in `select`",
                    wspan,
                  ),
                )
              }
              _ => ()
            }
          }
        }
        // In default mode, preserve open-table wildcard projection order and count
        // (upstream `prqlc` allows `SELECT *, *`); same-source ambiguity is resolved in `Frame`.
        new_cols.push(fc)
        projection_origins.push(WildcardExpansion)
        Ok(())
      }
    }
  }
  for pair in items {
    let (item_u, item_ctx) = pair
    match item_u.kind {
      Ident(["*"]) | Ident(["this", "*"]) => {
        for fc in input_frame.columns {
          match append_wildcard_col(fc, item_u.span) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
        }
        for q in input_scope.qualifiers {
          add_allowed_for_qid(q)
        }
      }
      Ident([alias_name, "*"]) => {
        let matched = self.columns_for_alias_with_schema(
          input_frame, input_scope, alias_name,
        )
        if matched.is_empty() {
          return Err(
            SemanticError::new(
              UndefinedIdent,
              "unknown table alias `\{alias_name}` in `\{alias_name}.*`",
              item_u.span,
            ),
          )
        }
        for fc in matched {
          match append_wildcard_col(fc, item_u.span) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
        }
        for q in match_bindings_for_alias(alias_name) {
          add_allowed_for_qid(q)
        }
      }
      Assign(alias_name, rhs) => {
        blocked_names.push(alias_name)
        let lowered = match
          self.lower_expr(
            rhs,
            input_frame,
            input_scope,
            state.transforms,
            Row(true, true),
            item_ctx,
          ) {
          Ok(l) => l
          Err(e) => return Err(e)
        }
        match
          self.demote_conflicting_select_cols(
            new_cols,
            projection_origins,
            local_computes,
            state.transforms,
            alias_name,
            None,
            None,
            ExplicitAssignment,
            item_u.span,
          ) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
        let compute_kind : @rq.ComputeKind = match lowered.atomic_window {
          Some(_) => Windowed
          None => Derived
        }
        let cid = match
          self.alloc_column(
            Some(alias_name),
            Computed(lowered.expr, compute_kind),
            item_u.span,
          ) {
          Ok(c) => c
          Err(e) => return Err(e)
        }
        self.set_field_binding(
          cid,
          self.user_binding_for_frame(input_frame.columns),
        )
        let tr_idx = state.transforms.length()
        state.transforms.push(
          Compute({
            id: cid,
            expr: lowered.expr,
            window: lowered.atomic_window,
            is_aggregation: false,
            name: Some(alias_name),
            span: item_u.span,
          }),
        )
        local_computes.set(cid, tr_idx)
        new_cols.push(Single(Some(alias_name), cid, None))
        projection_origins.push(ExplicitAssignment)
      }
      Ident(parts) => {
        // Direct column selection preserves its existing `cid`, name, and table alias
        // unless it expands a scalar `let` or function parameter into a computed expr.
        let lowered = match
          self.lower_expr(
            item_u,
            input_frame,
            input_scope,
            state.transforms,
            Row(true, true),
            item_ctx,
          ) {
          Ok(l) => l
          Err(e) => return Err(e)
        }
        match lowered.expr.kind {
          ColumnRef(cid) => {
            // Same-source dedup for unaliased `Ident` resolving directly to an
            // already-selected `cid` (e.g. `select {id, id}`, `select {e.id, id}`).
            let mut already_selected = false
            for existing in new_cols {
              match existing {
                Single(_, existing_cid, _) if existing_cid == cid => {
                  already_selected = true
                  break
                }
                _ => ()
              }
            }
            if already_selected {
              if self.policy.strict_duplicate_aliases {
                let dup_label = match self.columns[cid].name {
                  Some(n) => n
                  None => join_parts(parts)
                }
                return Err(
                  SemanticError::new(
                    DuplicateColumn,
                    "duplicate column name `\{dup_label}` in `select`",
                    item_u.span,
                  ),
                )
              }
              continue
            }
            let meta = self.columns[cid]
            let col_name = meta.name
            let is_explicit_qual = parts.length() == 2 && parts[0] != "this"
            let tbl_alias : String? = if is_explicit_qual {
              Some(parts[0])
            } else {
              let (_, a) = input_frame.lookup_cid_info(cid)
              match a {
                Some(_) => a
                None =>
                  match meta.origin {
                    TableColumn(_, tr_id, _) | TableWildcard(_, tr_id) => {
                      let mut found_alias : String? = None
                      for inp in input_frame.inputs {
                        if inp.table_ref_id == tr_id {
                          found_alias = inp.alias_name
                          break
                        }
                      }
                      found_alias
                    }
                    _ => None
                  }
              }
            }
            match col_name {
              Some(n) =>
                match
                  self.demote_conflicting_select_cols(
                    new_cols,
                    projection_origins,
                    local_computes,
                    state.transforms,
                    n,
                    tbl_alias,
                    None,
                    DirectReference,
                    item_u.span,
                  ) {
                  Ok(_) => ()
                  Err(e) => return Err(e)
                }
              None => ()
            }
            if is_explicit_qual {
              for q in match_bindings_for_alias(parts[0]) {
                if q.state is Active {
                  for i, slot in q.original {
                    match slot {
                      SourceField(_, scid, _, _) if scid == cid =>
                        if q.allowed.contains(i) {
                          add_one_slot(q.id.raw, i)
                        }
                      _ => ()
                    }
                  }
                }
              }
            } else {
              match col_name {
                Some(n) => blocked_names.push(n)
                None => ()
              }
            }
            new_cols.push(Single(col_name, cid, tbl_alias))
            projection_origins.push(DirectReference)
          }
          _ => {
            let inferred_name = if parts.length() == 1 {
              Some(parts[0])
            } else {
              None
            }
            match inferred_name {
              Some(n) =>
                match
                  self.demote_conflicting_select_cols(
                    new_cols,
                    projection_origins,
                    local_computes,
                    state.transforms,
                    n,
                    None,
                    None,
                    ComputedProjection,
                    item_u.span,
                  ) {
                  Ok(_) => ()
                  Err(e) => return Err(e)
                }
              None => ()
            }
            let compute_kind : @rq.ComputeKind = match lowered.atomic_window {
              Some(_) => Windowed
              None => Derived
            }
            let cid = match
              self.alloc_column(
                inferred_name,
                Computed(lowered.expr, compute_kind),
                item_u.span,
              ) {
              Ok(c) => c
              Err(e) => return Err(e)
            }
            self.set_field_binding(
              cid,
              self.user_binding_for_frame(input_frame.columns),
            )
            let tr_idx = state.transforms.length()
            state.transforms.push(
              Compute({
                id: cid,
                expr: lowered.expr,
                window: lowered.atomic_window,
                is_aggregation: false,
                name: inferred_name,
                span: item_u.span,
              }),
            )
            local_computes.set(cid, tr_idx)
            match inferred_name {
              Some(n) => blocked_names.push(n)
              None => ()
            }
            new_cols.push(Single(inferred_name, cid, None))
            projection_origins.push(ComputedProjection)
          }
        }
      }
      _ => {
        let lowered = match
          self.lower_expr(
            item_u,
            input_frame,
            input_scope,
            state.transforms,
            Row(true, true),
            item_ctx,
          ) {
          Ok(l) => l
          Err(e) => return Err(e)
        }
        let compute_kind : @rq.ComputeKind = match lowered.atomic_window {
          Some(_) => Windowed
          None => Derived
        }
        let cid = match
          self.alloc_column(
            None,
            Computed(lowered.expr, compute_kind),
            item_u.span,
          ) {
          Ok(c) => c
          Err(e) => return Err(e)
        }
        self.set_field_binding(
          cid,
          self.user_binding_for_frame(input_frame.columns),
        )
        let tr_idx = state.transforms.length()
        state.transforms.push(
          Compute({
            id: cid,
            expr: lowered.expr,
            window: lowered.atomic_window,
            is_aggregation: false,
            name: None,
            span: item_u.span,
          }),
        )
        local_computes.set(cid, tr_idx)
        new_cols.push(Single(None, cid, None))
        projection_origins.push(ComputedProjection)
      }
    }
  }
  if new_cols.is_empty() {
    return Err(
      SemanticError::new(
        InvalidArgument,
        "`select` produced an empty column frame",
        span,
      ),
    )
  }
  // Apply resolved per-slot source retention to an owned copy of the scope.
  // Only slots explicitly carried by a source-preserving projection item
  // (transparent `*`, qualified wildcard, or explicit qualified column) remain
  // persistent; ordinary/unqualified projections and SELECT same-name
  // replacements remove those slots. Copies never mutate the input snapshot.
  let updated_qualifiers : Array[QualifierBinding] = []
  for q in input_scope.qualifiers {
    if q.state is Active {
      let chosen : Array[Int32] = match held.get(q.id.raw) {
        Some(a) => a
        None => []
      }
      let new_allowed : Array[Int32] = []
      for idx in q.allowed {
        if chosen.contains(idx) {
          let mut blocked = false
          if idx >= 0 && idx < q.original.length() {
            match q.original[idx] {
              SourceField(Some(n), _, _, _) =>
                if blocked_names.contains(n) {
                  blocked = true
                }
              _ => ()
            }
          }
          if !blocked {
            new_allowed.push(idx)
          }
        }
      }
      let new_state : QualifierState = if new_allowed.is_empty() {
        Retired
      } else {
        Active
      }
      updated_qualifiers.push({ ..q, allowed: new_allowed, state: new_state, })
    } else {
      updated_qualifiers.push(q)
    }
  }
  let next_frame : Frame = {
    columns: new_cols,
    inputs: input_frame.inputs,
    sort: input_frame.sort,
    partition: input_frame.partition,
    window_frame: input_frame.window_frame,
  }
  state.frame = next_frame
  state.scope = self.reconcile_scope(next_frame, {
    qualifiers: updated_qualifiers,
    visible: input_scope.visible.copy(),
  })
  Ok(state)
}

///|
/// `select !{...}` exclusion logic:
/// - Removes explicit `Single` columns and `alias.*` wildcards.
/// - Errors with `InvalidArgument` if trying to exclude a column only present
///   inside an unknown-schema `All` wildcard, or if the resulting frame is empty.
fn Resolver::apply_select_exclude(
  self : Resolver,
  state : PipelineState,
  target : @syntax.Expr,
  ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[PipelineState, SemanticError] {
  let items = match self.extract_items_with_ctx(target, ctx) {
    Ok(it) => it
    Err(e) => return Err(e)
  }
  if items.is_empty() {
    return Err(
      SemanticError::new(
        InvalidArgument,
        "`select !{...}` requires at least one column to exclude",
        target.span,
      ),
    )
  }
  let next_frame = state.frame.clone()
  let actions : Array[ExcludeAction] = []
  for pair in items {
    let (item_u, _) = pair
    let res : ExcludeResult = match item_u.kind {
      Ident(["*"]) | Ident(["this", "*"]) =>
        return Err(
          SemanticError::new(
            InvalidArgument,
            "cannot exclude `*` as it would leave an empty column frame",
            item_u.span,
          ),
        )
      Ident([alias_name, "*"]) => {
        let r = next_frame.exclude_alias_wildcard(alias_name)
        match r {
          Removed => actions.push(ExcludeAlias(alias_name))
          _ => ()
        }
        r
      }
      Ident(["this", col_name]) | Ident([col_name]) => {
        let targets : Array[Int32] = []
        for col in next_frame.columns {
          match col {
            Single(Some(n), cid, _) if n == col_name =>
              if !targets.contains(cid) {
                targets.push(cid)
              }
            _ => ()
          }
        }
        let r = next_frame.exclude_unqualified(col_name)
        match r {
          Removed =>
            for cid in targets {
              actions.push(ExcludeUnqualified(cid))
            }
          _ => ()
        }
        r
      }
      Ident([alias_name, col_name]) => {
        let targets : Array[Int32] = []
        for col in next_frame.columns {
          match col {
            Single(Some(n), cid, Some(a)) if n == col_name && a == alias_name =>
              if !targets.contains(cid) {
                targets.push(cid)
              }
            _ => ()
          }
        }
        let r = next_frame.exclude_qualified(alias_name, col_name)
        match r {
          Removed =>
            for cid in targets {
              actions.push(ExcludeQualified(alias_name, cid))
            }
          _ => ()
        }
        r
      }
      _ =>
        return Err(
          SemanticError::new(
            InvalidArgument,
            "expected column name or `alias.*` inside `select !{...}`",
            item_u.span,
          ),
        )
    }
    match res {
      Removed => ()
      UnknownWildcardColumn(name) =>
        return Err(
          SemanticError::new(
            InvalidArgument,
            "cannot exclude column `\{name}` from a table with unknown schema `*`",
            item_u.span,
            hint="explicitly select known columns before excluding, or exclude the whole wildcard with `!{alias.*}`",
          ),
        )
      NotFound(name) =>
        return Err(
          SemanticError::new(
            UndefinedIdent,
            "column `\{name}` not found in current frame for `select !{...}`",
            item_u.span,
          ),
        )
      Ambiguous(msg) =>
        return Err(SemanticError::new(AmbiguousColumn, msg, item_u.span))
    }
  }
  if next_frame.columns.is_empty() {
    return Err(
      SemanticError::new(
        InvalidArgument,
        "`select !{...}` excluded all columns, leaving an empty column frame",
        span,
      ),
    )
  }
  let excluded_scope = self.apply_exclude_actions(state.scope, actions)
  state.scope = self.reconcile_scope(next_frame, excluded_scope)
  state.frame = next_frame
  Ok(state)
}

///|
/// Parse sort keys (materializing complex expressions as anonymous `Compute`
/// without adding them to `Frame.columns`).
fn Resolver::resolve_sort_keys(
  self : Resolver,
  arg : @syntax.Expr,
  frame : Frame,
  scope : RelationScope,
  transforms : Array[@rq.Transform],
  ctx : EvalCtx,
) -> Result[Array[@rq.ColumnSort], SemanticError] {
  let items = match self.extract_items_with_ctx(arg, ctx) {
    Ok(it) => it
    Err(e) => return Err(e)
  }
  if items.is_empty() {
    return Err(
      SemanticError::new(
        InvalidArgument,
        "`sort` requires at least one sort key",
        arg.span,
      ),
    )
  }
  let sorts : Array[@rq.ColumnSort] = []
  for pair in items {
    let (item_u, item_ctx) = pair
    let (direction, key_expr) : (@rq.SortDirection, @syntax.Expr) = match
      item_u.kind {
      Unary(Neg, inner) => (Desc, strip_parens(inner))
      Unary(Pos, inner) => (Asc, strip_parens(inner))
      Assign(_, _) =>
        return Err(
          SemanticError::new(
            InvalidArgument,
            "column assignment `=` is not allowed inside `sort`",
            item_u.span,
          ),
        )
      _ => (Asc, item_u)
    }
    let lowered = match
      self.lower_expr(
        key_expr,
        frame,
        scope,
        transforms,
        Row(true, true),
        item_ctx,
      ) {
      Ok(l) => l
      Err(e) => return Err(e)
    }
    let cid = match (lowered.expr.kind, lowered.atomic_window) {
      (ColumnRef(existing_cid), None) => existing_cid
      _ => {
        let compute_kind : @rq.ComputeKind = match lowered.atomic_window {
          Some(_) => Windowed
          None => Derived
        }
        let new_cid = match
          self.alloc_column(
            None,
            Computed(lowered.expr, compute_kind),
            key_expr.span,
          ) {
          Ok(c) => c
          Err(e) => return Err(e)
        }
        transforms.push(
          Compute({
            id: new_cid,
            expr: lowered.expr,
            window: lowered.atomic_window,
            is_aggregation: false,
            name: None,
            span: key_expr.span,
          }),
        )
        new_cid
      }
    }
    sorts.push({ direction, column: cid, })
  }
  Ok(sorts)
}

///|
/// `sort { a, -b }`
fn Resolver::apply_sort(
  self : Resolver,
  state : PipelineState,
  args : Array[@syntax.Expr],
  named_args : Array[@syntax.NamedArg],
  ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[PipelineState, SemanticError] {
  match reject_named_args("sort", named_args) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  if args.length() != 1 {
    return Err(
      SemanticError::new(
        InvalidArity,
        "`sort` expects 1 argument, got \{args.length()}",
        span,
      ),
    )
  }
  let sorts = match
    self.resolve_sort_keys(
      args[0],
      state.frame,
      state.scope,
      state.transforms,
      ctx,
    ) {
    Ok(s) => s
    Err(e) => return Err(e)
  }
  state.frame.sort = sorts
  if state.frame.partition.is_empty() {
    state.transforms.push(Sort(sorts))
    state.sql_sort = sorts.copy()
    if state.in_window {
      state.sort_mutated_in_window = true
    }
  }
  Ok(state)
}

///|
fn make_signed_int_expr(val : Int64, span : @syntax.Span) -> @rq.Expr {
  if val == -9223372036854775808L {
    {
      kind: Unary(Neg, { kind: Literal(Int("9223372036854775808")), span, }),
      span,
    }
  } else if val < 0L {
    let mag = (-val).to_string()
    { kind: Unary(Neg, { kind: Literal(Int(mag)), span, }), span, }
  } else {
    { kind: Literal(Int(val.to_string())), span, }
  }
}

///|
/// `take N` or `take start..end` (1-based inclusive; rejects negative bounds and `start > end`).
fn Resolver::apply_take(
  self : Resolver,
  state : PipelineState,
  args : Array[@syntax.Expr],
  named_args : Array[@syntax.NamedArg],
  ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[PipelineState, SemanticError] {
  match reject_named_args("take", named_args) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  if args.length() != 1 {
    return Err(
      SemanticError::new(
        InvalidArity,
        "`take` expects 1 argument, got \{args.length()}",
        span,
      ),
    )
  }
  let dummy : Array[@rq.Transform] = []
  let lowered = match
    self.lower_expr(
      args[0],
      Frame::empty(),
      RelationScope::empty(),
      dummy,
      PureScalar,
      ctx,
    ) {
    Ok(l) => l
    Err(e) => return Err(e)
  }
  let (range_start, range_end) : (@rq.Expr?, @rq.Expr?) = match
    lowered.expr.kind {
    Range(start_opt, end_opt) => {
      if start_opt is None && end_opt is None {
        return Err(
          SemanticError::new(
            InvalidTakeRange,
            "unbounded range `..` is not valid in `take`",
            args[0].span,
          ),
        )
      }
      let start_val : Int64? = match start_opt {
        Some(s) =>
          match s.kind {
            Param(_) => None
            _ =>
              match @rq.eval_const_int64(s) {
                Some(v) if v >= 1 => Some(v)
                Some(v) =>
                  return Err(
                    SemanticError::new(
                      InvalidTakeRange,
                      "`take` range start must be >= 1 (1-based inclusive), got \{v}",
                      s.span,
                    ),
                  )
                None =>
                  return Err(
                    SemanticError::new(
                      InvalidTakeRange,
                      "`take` range start must be a positive integer",
                      s.span,
                    ),
                  )
              }
          }
        None => None
      }
      let end_val : Int64? = match end_opt {
        Some(e) =>
          match e.kind {
            Param(_) => None
            _ =>
              match @rq.eval_const_int64(e) {
                Some(v) if v >= 0 => Some(v)
                Some(v) =>
                  return Err(
                    SemanticError::new(
                      InvalidTakeRange,
                      "`take` range end cannot be negative, got \{v}",
                      e.span,
                    ),
                  )
                None =>
                  return Err(
                    SemanticError::new(
                      InvalidTakeRange,
                      "`take` range end must be a non-negative integer",
                      e.span,
                    ),
                  )
              }
          }
        None => None
      }
      match (start_val, end_val) {
        (Some(s), Some(e)) if s > e =>
          return Err(
            SemanticError::new(
              InvalidTakeRange,
              "invalid `take` range: start (\{s}) must be <= end (\{e})",
              args[0].span,
            ),
          )
        _ => ()
      }
      (start_opt, end_opt)
    }
    Param(_) => (None, Some(lowered.expr))
    _ =>
      match @rq.eval_const_int64(lowered.expr) {
        Some(v) if v >= 0 => (None, Some(lowered.expr))
        Some(v) =>
          return Err(
            SemanticError::new(
              InvalidTakeRange,
              "`take` count cannot be negative, got \{v}",
              args[0].span,
            ),
          )
        None =>
          return Err(
            SemanticError::new(
              InvalidTakeRange,
              "`take` expects a non-negative integer or 1-based range `start..end`",
              args[0].span,
            ),
          )
      }
  }
  state.transforms.push(
    Take({
      range_start,
      range_end,
      partition: state.frame.partition.copy(),
      sort: state.frame.sort.copy(),
    }),
  )
  Ok(state)
}
