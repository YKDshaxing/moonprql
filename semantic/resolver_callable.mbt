///|
/// Invoke a user-defined function in relational pipeline position.
/// If `piped_state` is `Some(state)`, it is bound to the final positional parameter
/// as `CurrentRelation`.
fn Resolver::call_user_func_relation(
  self : Resolver,
  bid : Int32,
  fname : String,
  pos_params : Array[@syntax.FuncParam],
  named_params : Array[@syntax.FuncParam],
  return_ty : String?,
  body : @syntax.Expr,
  decl_env : Env,
  bound_env : Env,
  raw_args : Array[@syntax.Expr],
  raw_named : Array[@syntax.NamedArg],
  piped_state : PipelineState?,
  caller_ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[PipelineState, SemanticError] {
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
  let res = self.call_user_func_relation_body(
    bid, fname, pos_params, named_params, return_ty, body, decl_env, bound_env, raw_args,
    raw_named, piped_state, caller_ctx, span,
  )
  self.leave_call()
  res
}

///|
fn Resolver::callable_static_sig(
  self : Resolver,
  callable : Callable,
  span : @syntax.Span,
) -> Result[StaticFuncSig, SemanticError] {
  match callable {
    UserClosure(_, fname, decl_env, _, rem_pos, _, ret_ty, _) =>
      self.infer_func_static_sig(fname, rem_pos, ret_ty, decl_env, span)
    StdBuiltinPartial(spec, bound) =>
      Ok(slice_static_func_sig(std_builtin_static_sig(spec), bound.length()))
    StdCastPartial(bound) =>
      Ok(slice_static_func_sig(std_cast_static_sig(), bound.length()))
    StdTransformPartial(tr, bound_pos, _) =>
      Ok(
        slice_static_func_sig(std_transform_static_sig(tr), bound_pos.length()),
      )
  }
}

///|
/// Partially apply positional and named arguments onto a `UserClosure` without
/// entering the body (so `bid` is NOT added to `active_calls` yet).
fn Resolver::apply_partial_user_closure(
  self : Resolver,
  bid : Int32,
  fname : String,
  decl_env : Env,
  bound_env : Env,
  rem_pos : Array[@syntax.FuncParam],
  rem_named : Array[@syntax.FuncParam],
  return_ty : String?,
  body : @syntax.Expr,
  args : Array[BoundExpr],
  named_args : Array[@syntax.NamedArg],
  caller_ctx : EvalCtx,
  shadow : StaticFrameShadow,
  validate_types : Bool,
  span : @syntax.Span,
) -> Result[Callable, SemanticError] {
  match self.step(span) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let child_env = Env::new(Some(bound_env))
  for i in 0..<args.length() {
    if validate_types {
      let arg_ctx : EvalCtx = {
        env: args[i].env,
        active_calls: args[i].active_calls,
        active_vars: args[i].active_vars,
      }
      match
        self.validate_param_expr_type(
          fname,
          rem_pos[i],
          decl_env,
          args[i].expr,
          arg_ctx,
          shadow,
        ) {
        Ok(_) => ()
        Err(e) => return Err(e)
      }
    }
    child_env.bindings.set(rem_pos[i].name, Param(args[i]))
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
    let mut matched_param : @syntax.FuncParam? = None
    for np in rem_named {
      if np.name == na.name {
        matched_param = Some(np)
        break
      }
    }
    match matched_param {
      None =>
        return Err(
          SemanticError::new(
            UnknownNamedArg,
            "unknown named argument `\{na.name}` in call to `\{fname}`",
            na.span,
          ),
        )
      Some(np) => {
        if validate_types {
          match
            self.validate_param_expr_type(
              fname,
              np,
              decl_env,
              na.value,
              caller_ctx,
              shadow,
            ) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
        }
        provided_named.set(na.name, na.value)
        child_env.bindings.set(
          na.name,
          Param({
            expr: na.value,
            env: caller_ctx.env,
            active_calls: caller_ctx.active_calls,
            active_vars: caller_ctx.active_vars,
          }),
        )
      }
    }
  }
  let next_pos : Array[@syntax.FuncParam] = []
  for i in args.length()..<rem_pos.length() {
    next_pos.push(rem_pos[i])
  }
  let next_named : Array[@syntax.FuncParam] = []
  for np in rem_named {
    if !provided_named.contains(np.name) {
      next_named.push(np)
    }
  }
  Ok(
    UserClosure(
      bid, fname, decl_env, child_env, next_pos, next_named, return_ty, body,
    ),
  )
}

///|
/// Resolve an arbitrary expression (`Ident`, `Func`, `Var(Let)`, `Param`, or
/// curried/partially-applied `FuncCall`) into a `Callable`, tracking `active_vars`
/// and `self.step(span)` for cycle and expansion safety.
fn Resolver::resolve_callable(
  self : Resolver,
  expr : @syntax.Expr,
  ctx : EvalCtx,
  shadow : StaticFrameShadow,
) -> Result[Callable?, SemanticError] {
  self.resolve_callable_inner(expr, ctx, shadow, true)
}

///|
fn Resolver::resolve_callable_inner(
  self : Resolver,
  expr : @syntax.Expr,
  ctx : EvalCtx,
  shadow : StaticFrameShadow,
  validate_types : Bool,
) -> Result[Callable?, SemanticError] {
  let mut cur_u = strip_parens(expr)
  let mut cur_ctx = ctx
  let mut active_vars_copied = false
  while true {
    match cur_u.kind {
      Func(pos_p, named_p, ret_ty, body) =>
        return Ok(
          Some(
            UserClosure(
              -1,
              "<lambda>",
              cur_ctx.env,
              cur_ctx.env,
              pos_p,
              named_p,
              ret_ty,
              body,
            ),
          ),
        )
      Ident(parts) => {
        if parts.length() == 1 {
          match cur_ctx.env.lookup(parts) {
            Some(Param(bound)) => {
              match self.step(cur_u.span) {
                Ok(_) => ()
                Err(e) => return Err(e)
              }
              cur_ctx = {
                env: bound.env,
                active_calls: bound.active_calls,
                active_vars: bound.active_vars,
              }
              active_vars_copied = false
              cur_u = strip_parens(bound.expr)
              continue
            }
            _ => ()
          }
          if !validate_types && shadow.shadows_single(parts[0]) {
            return Ok(None)
          }
        }
        match self.resolve_env_lookup(cur_ctx.env, parts, cur_u.span) {
          Ok(Some(User(Func(bid, fname, pos_p, named_p, ret_ty, body, fenv)))) =>
            return Ok(
              Some(
                UserClosure(
                  bid, fname, fenv, fenv, pos_p, named_p, ret_ty, body,
                ),
              ),
            )
          Ok(Some(User(Var(bid, vname, vexpr, Let, venv, _)))) => {
            if cur_ctx.active_vars.contains(bid) {
              return Err(
                SemanticError::new(
                  RecursionDetected,
                  "cyclic variable expansion detected for `\{vname}`",
                  cur_u.span,
                ),
              )
            }
            match self.step(cur_u.span) {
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
            cur_u = strip_parens(vexpr)
            continue
          }
          Ok(Some(StdBuiltin(spec))) =>
            return Ok(Some(StdBuiltinPartial(spec, [])))
          Ok(Some(StdCast)) => return Ok(Some(StdCastPartial([])))
          Ok(Some(StdTransform(tr))) =>
            return Ok(Some(StdTransformPartial(tr, [], [])))
          Ok(Some(_)) => return Ok(None)
          Ok(None) =>
            if is_cast_ident(parts) {
              return Ok(Some(StdCastPartial([])))
            } else {
              match lookup_builtin(parts) {
                Some(spec) => return Ok(Some(StdBuiltinPartial(spec, [])))
                None =>
                  match lookup_transform_name(parts) {
                    Some(tr) => return Ok(Some(StdTransformPartial(tr, [], [])))
                    None => return Ok(None)
                  }
              }
            }
          Err(e) => return Err(e)
        }
      }
      FuncCall(callee, raw_args, named_args) => {
        match self.step(cur_u.span) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
        match self.enter_eval_depth(cur_u.span) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
        let base_res = self.resolve_callable_inner(
          callee, cur_ctx, shadow, validate_types,
        )
        self.leave_eval_depth()
        let base = match base_res {
          Ok(Some(c)) => c
          Ok(None) => return Ok(None)
          Err(e) => return Err(e)
        }
        let bound_args : Array[BoundExpr] = []
        for a in raw_args {
          bound_args.push({
            expr: a,
            env: cur_ctx.env,
            active_calls: cur_ctx.active_calls,
            active_vars: cur_ctx.active_vars,
          })
        }
        let ctx = cur_ctx
        let u = cur_u
        return match base {
          UserClosure(
            bid,
            fname,
            decl_env,
            bound_env,
            rem_pos,
            rem_named,
            ret_ty,
            body,
          ) =>
            if bound_args.length() < rem_pos.length() {
              match
                self.apply_partial_user_closure(
                  bid,
                  fname,
                  decl_env,
                  bound_env,
                  rem_pos,
                  rem_named,
                  ret_ty,
                  body,
                  bound_args,
                  named_args,
                  ctx,
                  shadow,
                  validate_types,
                  u.span,
                ) {
                Ok(next_c) => Ok(Some(next_c))
                Err(e) => Err(e)
              }
            } else if bound_args.length() == rem_pos.length() {
              // Saturated call in callable position: only resolves further if the body itself
              // evaluates to a function/callable (e.g. `let mk = a -> (b -> a + b); mk 1`).
              if !validate_types {
                return Ok(None)
              }
              if bid >= 0 && ctx.active_calls.contains(bid) {
                return Err(
                  SemanticError::new(
                    RecursionDetected,
                    "recursive call detected for function `\{fname}`",
                    u.span,
                  ),
                )
              }
              match self.enter_call(u.span) {
                Ok(_) => ()
                Err(e) => return Err(e)
              }
              let partial_res = self.apply_partial_user_closure(
                bid,
                fname,
                decl_env,
                bound_env,
                rem_pos,
                rem_named,
                ret_ty,
                body,
                bound_args,
                named_args,
                ctx,
                shadow,
                true,
                u.span,
              )
              let final_res = match partial_res {
                Err(e) => Err(e)
                Ok(
                  UserClosure(
                    _,
                    _,
                    c_decl_env,
                    c_bound_env,
                    _,
                    unbound_named,
                    c_ret_ty,
                    c_body,
                  ),
                ) => {
                  let body_calls = ctx.active_calls.copy()
                  if bid >= 0 {
                    body_calls.push(bid)
                  }
                  let mut def_err : SemanticError? = None
                  for np in unbound_named {
                    match np.default_value {
                      Some(def_expr) =>
                        c_bound_env.bindings.set(
                          np.name,
                          Param({
                            expr: def_expr,
                            env: c_decl_env,
                            active_calls: body_calls,
                            active_vars: ctx.active_vars,
                          }),
                        )
                      None => {
                        def_err = Some(
                          SemanticError::new(
                            InvalidArgument,
                            "missing default value for named parameter `\{np.name}`",
                            np.span,
                          ),
                        )
                        break
                      }
                    }
                  }
                  match def_err {
                    Some(e) => Err(e)
                    None =>
                      match
                        self.validate_func_return_type(
                          fname,
                          c_ret_ty,
                          c_decl_env,
                          u.span,
                        ) {
                        Err(e) => Err(e)
                        Ok(_) => {
                          let body_ctx : EvalCtx = {
                            env: c_bound_env,
                            active_calls: body_calls,
                            active_vars: ctx.active_vars,
                          }
                          self.resolve_callable_inner(
                            c_body, body_ctx, shadow, validate_types,
                          )
                        }
                      }
                  }
                }
                Ok(_) => Ok(None)
              }
              self.leave_call()
              final_res
            } else {
              Ok(None)
            }
          StdBuiltinPartial(spec, prev_bound) => {
            if !named_args.is_empty() {
              return Err(
                SemanticError::new(
                  UnknownNamedArg,
                  "built-in function `\{spec.canonical}` does not accept named argument `\{named_args[0].name}`",
                  named_args[0].span,
                ),
              )
            }
            let merged = prev_bound.copy()
            for ba in bound_args {
              merged.push(ba)
            }
            match spec.max_args {
              Some(max_n) if merged.length() < max_n =>
                Ok(Some(StdBuiltinPartial(spec, merged)))
              None => Ok(Some(StdBuiltinPartial(spec, merged)))
              _ => Ok(None)
            }
          }
          StdCastPartial(prev_bound) => {
            if !named_args.is_empty() {
              return Err(
                SemanticError::new(
                  UnknownNamedArg,
                  "`as` does not accept named argument `\{named_args[0].name}`",
                  named_args[0].span,
                ),
              )
            }
            let merged = prev_bound.copy()
            for ba in bound_args {
              merged.push(ba)
            }
            if merged.length() < 2 {
              Ok(Some(StdCastPartial(merged)))
            } else {
              Ok(None)
            }
          }
          StdTransformPartial(tr, prev_pos, prev_named) => {
            let merged_pos = prev_pos.copy()
            for ba in bound_args {
              merged_pos.push(ba)
            }
            let merged_named = prev_named.copy()
            for na in named_args {
              merged_named.push({
                name: na.name,
                expr: na.value,
                ctx,
                span: na.span,
              })
            }
            Ok(Some(StdTransformPartial(tr, merged_pos, merged_named)))
          }
        }
      }
      _ => return Ok(None)
    }
  }
  Ok(None)
}

///|
fn Resolver::infer_func_static_sig(
  self : Resolver,
  fname : String,
  pos_params : Array[@syntax.FuncParam],
  return_ty : String?,
  closure_env : Env,
  span : @syntax.Span,
) -> Result[StaticFuncSig, SemanticError] {
  let resolved_params : Array[ExpectedParamType?] = []
  for p in pos_params {
    match p.ty {
      Some(ty_name) =>
        match self.resolve_param_expected_type(fname, p, ty_name, closure_env) {
          Ok(exp) => resolved_params.push(Some(exp))
          Err(e) => return Err(e)
        }
      None => resolved_params.push(None)
    }
  }
  let resolved_ret : ExpectedParamType? = match return_ty {
    Some(ty_name) =>
      match
        self.resolve_type_annotation_str(
          fname, "return type", ty_name, closure_env, span,
        ) {
        Ok(exp) => Some(exp)
        Err(e) => return Err(e)
      }
    None => None
  }
  let n : Int32 = pos_params.length()
  Ok({
    min_pos_params: n,
    max_pos_params: Some(n),
    param_types: Some(resolved_params),
    return_type: resolved_ret,
  })
}

///|

///|
/// Exact `prqlc 0.13.14` static signatures for `std.as`, `std.*` transforms, and `std.*` builtins.
fn make_fixed_sig(
  param_types : Array[ExpectedParamType?],
  return_type : ExpectedParamType?,
) -> StaticFuncSig {
  let n : Int32 = param_types.length()
  {
    min_pos_params: n,
    max_pos_params: Some(n),
    param_types: Some(param_types),
    return_type,
  }
}

///|
fn std_cast_static_sig() -> StaticFuncSig {
  // std.as : func ? ? -> ?
  make_fixed_sig([None, None], None)
}

///|
fn std_transform_static_sig(name : String) -> StaticFuncSig {
  let rel_transform_ty = ExpFunc(Some([ExpRelation]), Some(ExpRelation))
  match name {
    "from" => make_fixed_sig([Some(ExpRelation)], Some(ExpRelation))
    "from_text" | "read_csv" | "read_parquet" | "read_json" =>
      make_fixed_sig([Some(ExpText)], Some(ExpRelation))
    "filter" =>
      make_fixed_sig([Some(ExpBool), Some(ExpRelation)], Some(ExpRelation))
    "select" | "derive" | "sort" | "take" | "aggregate" =>
      make_fixed_sig([None, Some(ExpRelation)], Some(ExpRelation))
    "append" | "remove" | "intersect" =>
      make_fixed_sig([Some(ExpRelation), Some(ExpRelation)], Some(ExpRelation))
    "window" | "loop" =>
      make_fixed_sig(
        [Some(rel_transform_ty), Some(ExpRelation)],
        Some(ExpRelation),
      )
    "group" =>
      make_fixed_sig(
        [None, Some(rel_transform_ty), Some(ExpRelation)],
        Some(ExpRelation),
      )
    "join" =>
      make_fixed_sig(
        [Some(ExpRelation), Some(ExpBool), Some(ExpRelation)],
        Some(ExpRelation),
      )
    _ => make_fixed_sig([None, Some(ExpRelation)], Some(ExpRelation))
  }
}

///|
fn std_builtin_static_sig(spec : BuiltinSpec) -> StaticFuncSig {
  let arr_ty = ExpArray(None)
  match spec.canonical {
    "std.count" => make_fixed_sig([Some(arr_ty)], Some(ExpInt))
    "std.sum"
    | "std.average"
    | "std.min"
    | "std.max"
    | "std.stddev"
    | "std.first"
    | "std.last"
    | "std.rank"
    | "std.rank_dense"
    | "std.row_number" => make_fixed_sig([Some(arr_ty)], None)
    "std.any" | "std.every" => make_fixed_sig([Some(arr_ty)], Some(ExpBool))
    "std.lag" | "std.lead" => make_fixed_sig([Some(ExpInt), Some(arr_ty)], None)
    "std.coalesce" => make_fixed_sig([None, None], None)
    "std.in" => make_fixed_sig([None, None], Some(ExpBool))
    "std.math.abs"
    | "std.math.sqrt"
    | "std.math.ln"
    | "std.math.log10"
    | "std.math.exp"
    | "std.math.cos"
    | "std.math.sin"
    | "std.math.tan"
    | "std.math.acos"
    | "std.math.asin"
    | "std.math.atan"
    | "std.math.degrees"
    | "std.math.radians" => make_fixed_sig([None], None)
    "std.math.pi" => make_fixed_sig([], Some(ExpFloat))
    "std.math.floor" | "std.math.ceil" => make_fixed_sig([None], Some(ExpInt))
    "std.math.round" | "std.math.pow" | "std.math.log" =>
      make_fixed_sig([None, None], None)
    "std.text.lower"
    | "std.text.upper"
    | "std.text.trim"
    | "std.text.ltrim"
    | "std.text.rtrim" => make_fixed_sig([None], Some(ExpText))
    "std.text.length" => make_fixed_sig([None], Some(ExpInt))
    "std.text.extract" =>
      make_fixed_sig([Some(ExpInt), Some(ExpInt), None], Some(ExpText))
    "std.text.replace" =>
      make_fixed_sig([Some(ExpText), Some(ExpText), None], Some(ExpText))
    "std.text.starts_with" | "std.text.contains" | "std.text.ends_with" =>
      make_fixed_sig([Some(ExpText), None], Some(ExpBool))
    "std.date.to_text" => make_fixed_sig([Some(ExpText), None], Some(ExpText))
    "std.regex" => make_fixed_sig([Some(ExpText), Some(ExpText)], Some(ExpBool))
    "std.concat" =>
      {
        min_pos_params: spec.min_args,
        max_pos_params: spec.max_args,
        param_types: None,
        return_type: Some(ExpText),
      }
    _ =>
      {
        min_pos_params: spec.min_args,
        max_pos_params: spec.max_args,
        param_types: None,
        return_type: None,
      }
  }
}

///|

///|
/// Match `from rel` or `from alias = rel` where `rel` resolves to `CurrentRelation`
/// inside a piped relational user function body.
fn Resolver::match_from_current_relation(
  self : Resolver,
  stage : @syntax.Expr,
  env : Env,
) -> Result[(Bool, String?), SemanticError] {
  let u = strip_parens(stage)
  match u.kind {
    FuncCall(callee, args, named_args) if args.length() == 1 &&
      named_args.is_empty() => {
      let callee_u = strip_parens(callee)
      let is_from = match callee_u.kind {
        Ident(parts) =>
          match self.resolve_env_lookup(env, parts, callee_u.span) {
            Ok(Some(StdTransform("from"))) => true
            Ok(Some(_)) => false
            Ok(None) => lookup_transform_name(parts) == Some("from")
            Err(e) => return Err(e)
          }
        _ => false
      }
      if !is_from {
        return Ok((false, None))
      }
      let arg_u = strip_parens(args[0])
      let (alias_opt, rel_expr) : (String?, @syntax.Expr) = match arg_u.kind {
        Assign(a, rhs) => (Some(a), strip_parens(rhs))
        _ => (None, arg_u)
      }
      match rel_expr.kind {
        Ident(parts) =>
          match env.lookup(parts) {
            Some(CurrentRelation) => Ok((true, alias_opt))
            _ => Ok((false, None))
          }
        _ => Ok((false, None))
      }
    }
    _ => Ok((false, None))
  }
}

///|
/// Build a cloned, re-aliased view of an active `PipelineState` for `from x = rel`
/// inside a piped user function, preserving all CIDs, lineage, sort, partition, and
/// window context without mutating the caller's frame.
fn Resolver::re_alias_piped_state(
  self : Resolver,
  state : PipelineState,
  new_alias : String,
  span : @syntax.Span,
) -> Result[PipelineState, SemanticError] {
  let cloned_frame = state.frame.clone()
  let mut wildcard_count : Int32 = 0
  for col in cloned_frame.columns {
    if col is All(_, _, _, _) {
      wildcard_count += 1
    }
  }
  if wildcard_count > 1 {
    return Err(
      SemanticError::new(
        InvalidTransform,
        "cannot re-alias a piped relation with multiple open wildcards to `\{new_alias}`",
        span,
        hint="narrow columns with `select { ... }` before re-aliasing the joined relation",
      ),
    )
  }
  // Build a fresh logical qualifier view over the current ordered output only.
  // Fields already lost from the visible frame are not restored, old qualifiers
  // are not inherited, and the caller's physical FrameInput identity fields are
  // never overwritten with a logical QualifierId.
  let (new_scope, _qid) = self.register_output_qualifier(
    new_alias,
    cloned_frame.columns,
  )
  for i in 0..<cloned_frame.columns.length() {
    match cloned_frame.columns[i] {
      Single(name, cid, _) =>
        cloned_frame.columns[i] = Single(name, cid, Some(new_alias))
      All(_, tid, tref_id, wc_cid) =>
        cloned_frame.columns[i] = All(Some(new_alias), tid, tref_id, wc_cid)
    }
  }
  Ok({
    transforms: state.transforms,
    frame: cloned_frame,
    scope: new_scope,
    in_window: state.in_window,
    sort_mutated_in_window: state.sort_mutated_in_window,
    sql_sort: state.sql_sort,
    window_entry_sql_sort: state.window_entry_sql_sort,
    reset_window_sort_anchor: state.reset_window_sort_anchor,
  })
}

///|
fn Resolver::call_user_func_relation_body(
  self : Resolver,
  bid : Int32,
  fname : String,
  pos_params : Array[@syntax.FuncParam],
  named_params : Array[@syntax.FuncParam],
  return_ty : String?,
  body : @syntax.Expr,
  decl_env : Env,
  bound_env : Env,
  raw_args : Array[@syntax.Expr],
  raw_named : Array[@syntax.NamedArg],
  piped_state : PipelineState?,
  caller_ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[PipelineState, SemanticError] {
  let has_piped = piped_state is Some(_)
  let provided_pos = raw_args.length() + (if has_piped { 1 } else { 0 })
  if provided_pos != pos_params.length() {
    return Err(
      SemanticError::new(
        InvalidArity,
        "function `\{fname}` expects \{pos_params.length()} positional argument(s), got \{provided_pos}",
        span,
      ),
    )
  }
  let child_env = Env::new(Some(bound_env))
  // Bind explicit positional arguments as lazy call-site thunks.
  let bound_pos : Array[BoundExpr] = []
  for i in 0..<raw_args.length() {
    let thunk : BoundExpr = {
      expr: raw_args[i],
      env: caller_ctx.env,
      active_calls: caller_ctx.active_calls,
      active_vars: caller_ctx.active_vars,
    }
    bound_pos.push(thunk)
    child_env.bindings.set(pos_params[i].name, Param(thunk))
  }
  if has_piped {
    child_env.bindings.set(
      pos_params[pos_params.length() - 1].name,
      CurrentRelation,
    )
  }
  // Prepare `body_calls` (including current `bid`) before binding default parameter
  // values so recursive defaults like `let f = x d:(f 1) -> ...` report `RecursionDetected`.
  let body_calls = caller_ctx.active_calls.copy()
  if bid >= 0 {
    body_calls.push(bid)
  }
  // Bind named arguments (validate unknown / duplicate) and fall back to defaults.
  let provided_named : Map[String, @syntax.Expr] = Map([])
  for na in raw_named {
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
  let rel_shadow : StaticFrameShadow = match piped_state {
    Some(st) => SingleFrame(st.frame)
    None => NoShadow
  }
  match
    self.validate_func_param_types(
      fname, pos_params, bound_pos, has_piped, named_params, provided_named, caller_ctx,
      decl_env, body_calls, rel_shadow, span,
    ) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let expected_ret = match
    self.validate_func_return_type(fname, return_ty, decl_env, span) {
    Ok(r) => r
    Err(e) => return Err(e)
  }
  if self.policy.strict_return_types {
    match expected_ret {
      Some(exp_r) =>
        match self.static_type_matches(exp_r, TyRelation, span) {
          Ok(true) => ()
          Ok(false) => {
            let exp_diag = format_expected_type_diag(return_ty, exp_r)
            return Err(
              SemanticError::new(
                InvalidArgument,
                "function `\{fname}`, return value expected type \{exp_diag}, but found type `relation`",
                span,
              ),
            )
          }
          Err(e) => return Err(e)
        }
      None => ()
    }
  }
  let body_ctx : EvalCtx = {
    env: child_env,
    active_calls: body_calls,
    active_vars: caller_ctx.active_vars,
  }
  // If `piped_state` is present, body either starts with `CurrentRelation`,
  // `from rel` / `from alias = rel` (where `rel` is `CurrentRelation`),
  // or directly lists transforms to apply onto `piped_state`.
  match piped_state {
    None => self.resolve_pipeline_state(body, body_ctx, None)
    Some(state) => {
      let body_u = strip_parens(body)
      match body_u.kind {
        Pipeline(stages) => {
          if stages.is_empty() {
            return Ok(state)
          }
          let first_u = strip_parens(stages[0])
          let (cur_init, idx0) : (PipelineState, Int32) = match first_u.kind {
            Ident(parts) =>
              match child_env.lookup(parts) {
                Some(CurrentRelation) => (state, 1)
                _ => (state, 0)
              }
            FuncCall(_, _, _) =>
              match self.match_from_current_relation(first_u, child_env) {
                Ok((true, Some(new_alias))) =>
                  match
                    self.re_alias_piped_state(state, new_alias, first_u.span) {
                    Ok(realiased) => (realiased, 1)
                    Err(e) => return Err(e)
                  }
                Ok((true, None)) => (state, 1)
                Ok((false, _)) => (state, 0)
                Err(e) => return Err(e)
              }
            _ => (state, 0)
          }
          let mut cur = cur_init
          for i in idx0..<stages.length() {
            cur = match self.apply_pipeline_stage(cur, stages[i], body_ctx) {
              Ok(next) => next
              Err(e) => return Err(e)
            }
          }
          Ok(cur)
        }
        Ident(parts) =>
          match child_env.lookup(parts) {
            Some(CurrentRelation) => Ok(state)
            _ => self.apply_pipeline_stage(state, body_u, body_ctx)
          }
        FuncCall(_, _, _) =>
          match self.match_from_current_relation(body_u, child_env) {
            Ok((true, Some(new_alias))) =>
              self.re_alias_piped_state(state, new_alias, body_u.span)
            Ok((true, None)) => Ok(state)
            Ok((false, _)) => self.apply_pipeline_stage(state, body_u, body_ctx)
            Err(e) => Err(e)
          }
        _ => self.apply_pipeline_stage(state, body_u, body_ctx)
      }
    }
  }
}
