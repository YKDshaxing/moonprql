///|
/// Built-in and structured PRQL 0.13 parameter type annotations supported by
/// `validate_func_param_types` and `type` declarations.
/// `ExpAlias(bid, name, target)` preserves alias identity for O(N) diamond-DAG
/// compatibility memoization and readable, bounded diagnostic formatting.
priv enum ExpectedParamType {
  ExpInt
  ExpFloat
  ExpText
  ExpBool
  ExpDate
  ExpTime
  ExpTimestamp
  ExpArray(ExpectedParamType?)
  ExpRange
  ExpFunc(Array[ExpectedParamType]?, ExpectedParamType?)
  ExpRelation
  ExpTuple(Array[(String?, ExpectedParamType)]?, Bool)
  ExpAlias(Int32, String, ExpectedParamType)
}

///|
fn unwrap_expected_alias(ty : ExpectedParamType) -> ExpectedParamType {
  let mut cur = ty
  while true {
    match cur {
      ExpAlias(_, _, inner) => cur = inner
      _ => return cur
    }
  }
  cur
}

///|
fn utf8_byte_len(s : String) -> Int32 {
  let mut total : Int32 = 0
  for ch in s {
    let code = ch.to_int()
    if code <= 0x7F {
      total += 1
    } else if code <= 0x7FF {
      total += 2
    } else if code <= 0xFFFF {
      total += 3
    } else {
      total += 4
    }
  }
  total
}

///|
priv struct BoundedTypeFmt {
  parts : Array[(String, Int32)]
  mut written_bytes : Int32
  max_bytes : Int32
  mut truncated : Bool
}

///|
fn BoundedTypeFmt::write(self : BoundedTypeFmt, s : String) -> Unit {
  if self.truncated {
    return
  }
  let n = utf8_byte_len(s)
  if self.written_bytes + n <= self.max_bytes {
    self.parts.push((s, n))
    self.written_bytes += n
    return
  }
  // Truncate cleanly on a chunk boundary and strictly reserve 3 UTF-8 bytes for "...".
  while !self.parts.is_empty() && self.written_bytes + 3 > self.max_bytes {
    match self.parts.pop() {
      Some((_, prev_n)) => self.written_bytes -= prev_n
      None => break
    }
  }
  if self.written_bytes + 3 <= self.max_bytes {
    self.parts.push(("...", 3))
    self.written_bytes += 3
  }
  self.truncated = true
}

///|
fn BoundedTypeFmt::to_string(self : BoundedTypeFmt) -> String {
  let sb = StringBuilder()
  for part in self.parts {
    sb.write_string(part.0)
  }
  sb.to_string()
}

///|
fn write_expected_type_bounded(
  ty : ExpectedParamType,
  depth : Int32,
  max_depth : Int32,
  fmt : BoundedTypeFmt,
) -> Unit {
  if fmt.truncated {
    return
  }
  if depth > 0 {
    match ty {
      ExpAlias(_, name, _) => {
        fmt.write(name)
        return
      }
      _ => ()
    }
  }
  let inner = unwrap_expected_alias(ty)
  if depth >= max_depth {
    match inner {
      ExpInt => fmt.write("int")
      ExpFloat => fmt.write("float")
      ExpText => fmt.write("text")
      ExpBool => fmt.write("bool")
      ExpDate => fmt.write("date")
      ExpTime => fmt.write("time")
      ExpTimestamp => fmt.write("timestamp")
      ExpArray(None) => fmt.write("array")
      ExpRange => fmt.write("range")
      ExpFunc(None, None) => fmt.write("func")
      ExpRelation => fmt.write("relation")
      ExpTuple(None, _) => fmt.write("tuple")
      _ => fmt.write("...")
    }
    return
  }
  match inner {
    ExpInt => fmt.write("int")
    ExpFloat => fmt.write("float")
    ExpText => fmt.write("text")
    ExpBool => fmt.write("bool")
    ExpDate => fmt.write("date")
    ExpTime => fmt.write("time")
    ExpTimestamp => fmt.write("timestamp")
    ExpArray(None) => fmt.write("array")
    ExpArray(Some(elem)) => {
      fmt.write("[")
      write_expected_type_bounded(elem, depth + 1, max_depth, fmt)
      if !fmt.truncated {
        fmt.write("]")
      }
    }
    ExpRange => fmt.write("range")
    ExpFunc(None, None) => fmt.write("func")
    ExpFunc(params_opt, ret_opt) => {
      fmt.write("func")
      match params_opt {
        Some(params) =>
          for p in params {
            if fmt.truncated {
              break
            }
            fmt.write(" ")
            write_expected_type_bounded(p, depth + 1, max_depth, fmt)
          }
        None => ()
      }
      match ret_opt {
        Some(ret) if !fmt.truncated => {
          fmt.write(" -> ")
          write_expected_type_bounded(ret, depth + 1, max_depth, fmt)
        }
        _ => ()
      }
    }
    ExpRelation => fmt.write("relation")
    ExpTuple(None, _) => fmt.write("tuple")
    ExpTuple(Some(fields), has_wc) => {
      if fields.is_empty() && !has_wc {
        fmt.write("{}")
        return
      }
      fmt.write("{")
      for i in 0..<fields.length() {
        if fmt.truncated {
          break
        }
        if i > 0 {
          fmt.write(", ")
        }
        let (fname, fty) = fields[i]
        match fname {
          Some(n) => {
            fmt.write(n)
            fmt.write(" = ")
            write_expected_type_bounded(fty, depth + 1, max_depth, fmt)
          }
          None => write_expected_type_bounded(fty, depth + 1, max_depth, fmt)
        }
      }
      if has_wc && !fmt.truncated {
        if !fields.is_empty() {
          fmt.write(", ")
        }
        fmt.write("..")
      }
      if !fmt.truncated {
        fmt.write("}")
      }
    }
    ExpAlias(_, name, _) => fmt.write(name)
  }
}

///|
/// Format an `ExpectedParamType` with strict depth (6) and UTF-8 byte (256) budgets,
/// preferring nested alias names so even deep diamond type DAGs render in O(1) time/space.
fn ExpectedParamType::as_str(self : ExpectedParamType) -> String {
  let fmt : BoundedTypeFmt = {
    parts: [],
    written_bytes: 0,
    max_bytes: 256,
    truncated: false,
  }
  write_expected_type_bounded(self, 0, 6, fmt)
  fmt.to_string()
}

///|
/// Static signature information captured for function values (`let` functions,
/// lambdas, `std.as`, `std.*` transforms, and `std.*` builtins) during higher-order
/// `func` type validation.
priv struct StaticFuncSig {
  min_pos_params : Int32
  max_pos_params : Int32?
  param_types : Array[ExpectedParamType?]?
  return_type : ExpectedParamType?
}

///|
/// Statically inferred expression type produced by the pure read-only AST/Env analyzer.
priv enum StaticExprType {
  TyInt
  TyFloat
  TyText
  TyBool
  TyDate
  TyTime
  TyTimestamp
  TyNull
  TyArray
  TyInlineTable
  TyRelation
  TyRange
  TyFunc(StaticFuncSig?)
  TyTuple
  TyUnknown
}

///|
fn static_expr_types_equal_for_case(
  a : StaticExprType,
  b : StaticExprType,
) -> Bool {
  match (a, b) {
    (TyInt, TyInt)
    | (TyFloat, TyFloat)
    | (TyText, TyText)
    | (TyBool, TyBool)
    | (TyDate, TyDate)
    | (TyTime, TyTime)
    | (TyTimestamp, TyTimestamp)
    | (TyNull, TyNull)
    | (TyArray, TyArray)
    | (TyInlineTable, TyInlineTable)
    | (TyRelation, TyRelation)
    | (TyRange, TyRange)
    | (TyTuple, TyTuple)
    | (TyUnknown, TyUnknown) => true
    _ => false
  }
}

///|
fn StaticFuncSig::as_str(self : StaticFuncSig) -> String {
  let fmt : BoundedTypeFmt = {
    parts: [],
    written_bytes: 0,
    max_bytes: 256,
    truncated: false,
  }
  fmt.write("func")
  match self.param_types {
    Some(params) =>
      for p in params {
        if fmt.truncated {
          break
        }
        fmt.write(" ")
        match p {
          Some(ty) => write_expected_type_bounded(ty, 1, 6, fmt)
          None => fmt.write("?")
        }
      }
    None => ()
  }
  match self.return_type {
    Some(ret) if !fmt.truncated => {
      fmt.write(" -> ")
      write_expected_type_bounded(ret, 1, 6, fmt)
    }
    _ => ()
  }
  fmt.to_string()
}

///|
fn StaticExprType::as_str(self : StaticExprType) -> String {
  match self {
    TyInt => "int"
    TyFloat => "float"
    TyText => "text"
    TyBool => "bool"
    TyDate => "date"
    TyTime => "time"
    TyTimestamp => "timestamp"
    TyNull => "null"
    TyArray => "array"
    TyInlineTable => "relation"
    TyRelation => "relation"
    TyRange => "range"
    TyFunc(Some(sig)) => sig.as_str()
    TyFunc(None) => "func"
    TyTuple => "tuple"
    TyUnknown => "unknown"
  }
}

///|
/// Resolve a `@syntax.TypeExpr` in lexical `env`, expanding `type` aliases and
/// `import`ed types with cycle detection (`active_types`), iterative pure-alias
/// chain unwinding (O(1) stack depth for arbitrarily deep acyclic alias chains),
/// and recursion depth guarding for compound `Tuple`/`Array`/`Func` types.
fn Resolver::resolve_type_expr(
  self : Resolver,
  ty : @syntax.TypeExpr,
  env : Env,
  active_types : Array[Int32],
) -> Result[ExpectedParamType, SemanticError] {
  let mut cur_ty = ty
  let mut cur_env = env
  let chain : Array[(Int32, String)] = []
  let chain_bids : Map[Int32, Bool] = Map([])
  while true {
    match self.step(cur_ty.span) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
    match cur_ty.kind {
      Named(parts) => {
        if parts.is_empty() {
          return Err(
            SemanticError::new(UndefinedIdent, "empty type name", cur_ty.span),
          )
        }
        match self.resolve_env_lookup(cur_env, parts, cur_ty.span) {
          Err(e) => return Err(e)
          Ok(Some(User(TypeDef(bid, tname, rhs, def_env, def_span)))) => {
            let err_span = if cur_ty.span.len() > 0 {
              cur_ty.span
            } else {
              def_span
            }
            if active_types.contains(bid) || chain_bids.contains(bid) {
              return Err(
                SemanticError::new(
                  RecursionDetected,
                  "cyclic type definition detected for `\{tname}`",
                  err_span,
                ),
              )
            }
            match self.resolved_types.get(bid) {
              Some(cached) => {
                let mut acc = cached
                let mut k = chain.length() - 1
                while k >= 0 {
                  let (cbid, cname) = chain[k]
                  acc = ExpAlias(cbid, cname, acc)
                  self.resolved_types.set(cbid, acc)
                  k -= 1
                }
                return Ok(acc)
              }
              None => ()
            }
            chain.push((bid, tname))
            chain_bids.set(bid, true)
            cur_ty = rhs
            cur_env = def_env
            continue
          }
          Ok(Some(StdType(exp))) => {
            let mut acc = exp
            let mut k = chain.length() - 1
            while k >= 0 {
              let (cbid, cname) = chain[k]
              acc = ExpAlias(cbid, cname, acc)
              self.resolved_types.set(cbid, acc)
              k -= 1
            }
            return Ok(acc)
          }
          Ok(Some(User(Var(_, vname, _, _, _, _)))) =>
            return Err(
              SemanticError::new(
                InvalidArgument,
                "expected a type, but found value `\{vname}`",
                cur_ty.span,
              ),
            )
          Ok(Some(User(Func(_, fname, _, _, _, _, _)))) =>
            return Err(
              SemanticError::new(
                InvalidArgument,
                "expected a type, but found function `\{fname}`",
                cur_ty.span,
              ),
            )
          Ok(Some(User(Param(_)))) | Ok(Some(User(CurrentRelation))) =>
            return Err(
              SemanticError::new(
                InvalidArgument,
                "expected a type, but found value `\{join_parts(parts)}`",
                cur_ty.span,
              ),
            )
          Ok(Some(StdBuiltin(_)))
          | Ok(Some(StdTransform(_)))
          | Ok(Some(StdCast)) =>
            return Err(
              SemanticError::new(
                InvalidArgument,
                "expected a type, but found `\{join_parts(parts)}`",
                cur_ty.span,
              ),
            )
          Ok(Some(Module(_)))
          | Ok(Some(StdModule(_)))
          | Ok(Some(User(Import(_, _, _, _)))) =>
            return Err(
              SemanticError::new(
                InvalidArgument,
                "expected a type, but found `\{join_parts(parts)}`",
                cur_ty.span,
              ),
            )
          Ok(None) => ()
        }
        let builtin_name : String? = match parts {
          [name] => Some(name)
          ["std", name] => Some(name)
          _ => None
        }
        let base_exp = match builtin_name {
          Some(name) =>
            match parse_builtin_type_name(name) {
              Some(exp) => exp
              None =>
                return Err(
                  SemanticError::new(
                    UndefinedIdent,
                    "unknown type `\{join_parts(parts)}`",
                    cur_ty.span,
                  ),
                )
            }
          None =>
            return Err(
              SemanticError::new(
                UndefinedIdent,
                "unknown type `\{join_parts(parts)}`",
                cur_ty.span,
              ),
            )
        }
        let mut acc = base_exp
        let mut k = chain.length() - 1
        while k >= 0 {
          let (cbid, cname) = chain[k]
          acc = ExpAlias(cbid, cname, acc)
          self.resolved_types.set(cbid, acc)
          k -= 1
        }
        return Ok(acc)
      }
      _ => break
    }
  }
  let next_active = if chain.is_empty() {
    active_types
  } else {
    let copied = active_types.copy()
    for pair in chain {
      let (cbid, _) = pair
      copied.push(cbid)
    }
    copied
  }
  match self.enter_eval_depth(cur_ty.span) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let compound_res : Result[ExpectedParamType, SemanticError] = match
    cur_ty.kind {
    Tuple(fields) => {
      let resolved : Array[(String?, ExpectedParamType)] = []
      let mut has_wc = false
      let mut field_err : SemanticError? = None
      for field in fields {
        match field {
          Single(name_opt, fty) =>
            match self.resolve_type_expr(fty, cur_env, next_active) {
              Ok(t) => resolved.push((name_opt, t))
              Err(e) => {
                field_err = Some(e)
                break
              }
            }
          Wildcard => has_wc = true
        }
      }
      match field_err {
        Some(e) => Err(e)
        None => Ok(ExpTuple(Some(resolved), has_wc))
      }
    }
    Array(None) => Ok(ExpArray(None))
    Array(Some(elem)) =>
      match self.resolve_type_expr(elem, cur_env, next_active) {
        Ok(exp) => Ok(ExpArray(Some(exp)))
        Err(e) => Err(e)
      }
    Func(params_opt, ret_opt) => {
      let mut sig_err : SemanticError? = None
      let resolved_params : Array[ExpectedParamType]? = match params_opt {
        Some(params) => {
          let out : Array[ExpectedParamType] = []
          for pty in params {
            match self.resolve_type_expr(pty, cur_env, next_active) {
              Ok(t) => out.push(t)
              Err(e) => {
                sig_err = Some(e)
                break
              }
            }
          }
          Some(out)
        }
        None => None
      }
      match sig_err {
        Some(e) => Err(e)
        None => {
          let resolved_ret : ExpectedParamType? = match ret_opt {
            Some(rty) =>
              match self.resolve_type_expr(rty, cur_env, next_active) {
                Ok(t) => Some(t)
                Err(e) => {
                  sig_err = Some(e)
                  None
                }
              }
            None => None
          }
          match sig_err {
            Some(e) => Err(e)
            None => Ok(ExpFunc(resolved_params, resolved_ret))
          }
        }
      }
    }
    Named(_) =>
      Err(
        SemanticError::new(
          InvalidArgument,
          "unexpected unresolved named type",
          cur_ty.span,
        ),
      )
  }
  self.leave_eval_depth()
  match compound_res {
    Ok(base) => {
      let mut acc = base
      let mut k = chain.length() - 1
      while k >= 0 {
        let (cbid, cname) = chain[k]
        acc = ExpAlias(cbid, cname, acc)
        self.resolved_types.set(cbid, acc)
        k -= 1
      }
      Ok(acc)
    }
    Err(e) => Err(e)
  }
}

///|
fn Resolver::resolve_type_annotation_str(
  self : Resolver,
  fname : String,
  target_label : String,
  ty_name : String,
  closure_env : Env,
  err_span : @syntax.Span,
) -> Result[ExpectedParamType, SemanticError] {
  let wrapper_src = "type __param_ty = " + ty_name
  let ty_expr = match
    @syntax.parse_with_limits(wrapper_src, self.limits.parse) {
    Ok(prog) =>
      if prog.stmts.length() == 1 {
        match prog.stmts[0].kind {
          TypeDef(_, te) => te
          _ =>
            return Err(
              SemanticError::new(
                InvalidArgument,
                "function `\{fname}`, \{target_label} has unknown type annotation `\{ty_name}`",
                err_span,
              ),
            )
        }
      } else {
        return Err(
          SemanticError::new(
            InvalidArgument,
            "function `\{fname}`, \{target_label} has unknown type annotation `\{ty_name}`",
            err_span,
          ),
        )
      }
    Err(_) =>
      return Err(
        SemanticError::new(
          InvalidArgument,
          "function `\{fname}`, \{target_label} has unknown type annotation `\{ty_name}`",
          err_span,
        ),
      )
  }
  match self.resolve_type_expr(ty_expr, closure_env, []) {
    Ok(exp) => Ok(exp)
    Err(e) =>
      match e.code {
        RecursionDetected | ExpansionStepsExceeded =>
          Err(SemanticError::new(e.code, e.message, err_span))
        UndefinedIdent if e.message.has_prefix("unknown imported name") =>
          Err(SemanticError::new(UndefinedIdent, e.message, err_span))
        UndefinedIdent =>
          Err(
            SemanticError::new(
              InvalidArgument,
              "function `\{fname}`, \{target_label} has unknown type annotation `\{ty_name}`",
              err_span,
            ),
          )
        _ => Err(SemanticError::new(e.code, e.message, err_span))
      }
  }
}

///|
fn Resolver::resolve_param_expected_type(
  self : Resolver,
  fname : String,
  param : @syntax.FuncParam,
  ty_name : String,
  closure_env : Env,
) -> Result[ExpectedParamType, SemanticError] {
  self.resolve_type_annotation_str(
    fname,
    "param `\{param.name}`",
    ty_name,
    closure_env,
    param.span,
  )
}

///|
fn Resolver::validate_func_return_type(
  self : Resolver,
  fname : String,
  return_ty : String?,
  closure_env : Env,
  span : @syntax.Span,
) -> Result[ExpectedParamType?, SemanticError] {
  match return_ty {
    None => Ok(None)
    Some(ty_name) =>
      match
        self.resolve_type_annotation_str(
          fname, "return type", ty_name, closure_env, span,
        ) {
        Ok(exp) => Ok(Some(exp))
        Err(e) => Err(e)
      }
  }
}

///|
fn expected_to_static_type(ty_opt : ExpectedParamType?) -> StaticExprType {
  match ty_opt {
    None => TyUnknown
    Some(ty) =>
      match unwrap_expected_alias(ty) {
        ExpInt => TyInt
        ExpFloat => TyFloat
        ExpText => TyText
        ExpBool => TyBool
        ExpDate => TyDate
        ExpTime => TyTime
        ExpTimestamp => TyTimestamp
        ExpArray(_) => TyArray
        ExpRange => TyRange
        ExpRelation => TyRelation
        ExpTuple(_, _) => TyTuple
        ExpFunc(params_opt, ret_opt) =>
          match params_opt {
            Some(ps) => {
              let pts : Array[ExpectedParamType?] = []
              for p in ps {
                pts.push(Some(p))
              }
              TyFunc(Some(make_fixed_sig(pts, ret_opt)))
            }
            None =>
              TyFunc(
                Some({
                  min_pos_params: 0,
                  max_pos_params: None,
                  param_types: None,
                  return_type: ret_opt,
                }),
              )
          }
        ExpAlias(_, _, _) => TyUnknown
      }
  }
}

///|
fn slice_static_func_sig(
  sig : StaticFuncSig,
  supplied : Int32,
) -> StaticFuncSig {
  let min_rem = if sig.min_pos_params > supplied {
    sig.min_pos_params - supplied
  } else {
    0
  }
  let max_rem : Int32? = match sig.max_pos_params {
    Some(m) => Some(if m > supplied { m - supplied } else { 0 })
    None => None
  }
  let param_rem : Array[ExpectedParamType?]? = match sig.param_types {
    Some(ps) => {
      let rest : Array[ExpectedParamType?] = []
      for i in supplied..<ps.length() {
        rest.push(ps[i])
      }
      Some(rest)
    }
    None => None
  }
  {
    min_pos_params: min_rem,
    max_pos_params: max_rem,
    param_types: param_rem,
    return_type: sig.return_type,
  }
}

///|
fn Resolver::expected_types_compatible_inner(
  self : Resolver,
  expected : ExpectedParamType,
  actual : ExpectedParamType,
  memo : Map[(Int32, Int32), Bool],
  span : @syntax.Span,
) -> Result[Bool, SemanticError] {
  match self.step(span) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  match (expected, actual) {
    (ExpAlias(b1, _, inner1), ExpAlias(b2, _, inner2)) => {
      if b1 == b2 {
        return Ok(true)
      }
      let key = (b1, b2)
      match memo.get(key) {
        Some(res) => return Ok(res)
        None => ()
      }
      // Guard against any hypothetical cycle while computing.
      memo.set(key, true)
      let res = match
        self.expected_types_compatible_inner(inner1, inner2, memo, span) {
        Ok(r) => r
        Err(e) => return Err(e)
      }
      memo.set(key, res)
      return Ok(res)
    }
    (ExpAlias(_, _, inner1), _) =>
      return self.expected_types_compatible_inner(inner1, actual, memo, span)
    (_, ExpAlias(_, _, inner2)) =>
      return self.expected_types_compatible_inner(expected, inner2, memo, span)
    _ => ()
  }
  match (expected, actual) {
    (ExpInt, ExpInt)
    | (ExpFloat, ExpFloat)
    | (ExpText, ExpText)
    | (ExpBool, ExpBool)
    | (ExpDate, ExpDate)
    | (ExpTime, ExpTime)
    | (ExpTimestamp, ExpTimestamp)
    | (ExpRange, ExpRange)
    | (ExpRelation, ExpRelation) => Ok(true)
    (ExpArray(None), ExpArray(_)) | (ExpArray(_), ExpArray(None)) => Ok(true)
    (ExpArray(None), ExpRelation) | (ExpRelation, ExpArray(None)) => Ok(true)
    (ExpArray(Some(e1)), ExpArray(Some(e2))) =>
      self.expected_types_compatible_inner(e1, e2, memo, span)
    (ExpArray(Some(elem)), ExpRelation) | (ExpRelation, ExpArray(Some(elem))) =>
      Ok(unwrap_expected_alias(elem) is ExpTuple(_, _))
    (ExpTuple(None, _), ExpTuple(_, _)) | (ExpTuple(_, _), ExpTuple(None, _)) =>
      Ok(true)
    (ExpTuple(Some(f1), w1), ExpTuple(Some(f2), w2)) => {
      if !w1 && !w2 && f1.length() != f2.length() {
        return Ok(false)
      }
      if !w1 && f2.length() > f1.length() {
        return Ok(false)
      }
      if !w2 && f1.length() > f2.length() {
        return Ok(false)
      }
      let min_len = if f1.length() < f2.length() {
        f1.length()
      } else {
        f2.length()
      }
      for i in 0..<min_len {
        match
          self.expected_types_compatible_inner(f1[i].1, f2[i].1, memo, span) {
          Ok(true) => ()
          Ok(false) => return Ok(false)
          Err(e) => return Err(e)
        }
      }
      Ok(true)
    }
    (ExpFunc(None, None), ExpFunc(_, _))
    | (ExpFunc(_, _), ExpFunc(None, None)) => Ok(true)
    (ExpFunc(p1, r1), ExpFunc(p2, r2)) => {
      let a1 : Array[ExpectedParamType] = match p1 {
        Some(ps) => ps
        None => []
      }
      let a2 : Array[ExpectedParamType] = match p2 {
        Some(ps) => ps
        None => []
      }
      if a1.length() != a2.length() {
        return Ok(false)
      }
      for i in 0..<a1.length() {
        match self.expected_types_compatible_inner(a1[i], a2[i], memo, span) {
          Ok(true) => ()
          Ok(false) => return Ok(false)
          Err(e) => return Err(e)
        }
      }
      match (r1, r2) {
        (Some(rt1), Some(rt2)) =>
          self.expected_types_compatible_inner(rt1, rt2, memo, span)
        _ => Ok(true)
      }
    }
    _ => Ok(false)
  }
}

///|
fn Resolver::expected_types_compatible(
  self : Resolver,
  expected : ExpectedParamType,
  actual : ExpectedParamType,
  span : @syntax.Span,
) -> Result[Bool, SemanticError] {
  let memo : Map[(Int32, Int32), Bool] = Map([])
  self.expected_types_compatible_inner(expected, actual, memo, span)
}

///|
fn format_expected_type_diag(
  raw_ty_opt : String?,
  expected : ExpectedParamType,
) -> String {
  match raw_ty_opt {
    Some(raw_ty) => {
      let exp_str = expected.as_str()
      if raw_ty == exp_str || raw_ty == "std." + exp_str {
        "`\{raw_ty}`"
      } else {
        "`\{raw_ty}` (expands to `\{exp_str}`)"
      }
    }
    None =>
      match expected {
        ExpAlias(_, alias_name, _) => {
          let exp_str = expected.as_str()
          if alias_name == exp_str {
            "`\{alias_name}`"
          } else {
            "`\{alias_name}` (expands to `\{exp_str}`)"
          }
        }
        _ => "`\{expected.as_str()}`"
      }
  }
}

///|
fn Resolver::static_type_matches(
  self : Resolver,
  expected : ExpectedParamType,
  actual : StaticExprType,
  span : @syntax.Span,
) -> Result[Bool, SemanticError] {
  let exp_u = unwrap_expected_alias(expected)
  match (exp_u, actual) {
    (_, TyUnknown) => Ok(true)
    (ExpInt, TyInt | TyNull) => Ok(true)
    (ExpFloat, TyFloat | TyNull) => Ok(true)
    (ExpText, TyText | TyNull) => Ok(true)
    (ExpBool, TyBool | TyNull) => Ok(true)
    (ExpDate, TyDate | TyNull) => Ok(true)
    (ExpTime, TyTime | TyNull) => Ok(true)
    (ExpTimestamp, TyTimestamp | TyNull) => Ok(true)
    (ExpArray(Some(elem)), TyRelation | TyInlineTable | TyArray | TyNull) =>
      match actual {
        TyRelation => Ok(unwrap_expected_alias(elem) is ExpTuple(_, _))
        _ => Ok(true)
      }
    (ExpArray(None), TyArray | TyInlineTable | TyRelation | TyNull) => Ok(true)
    (ExpTuple(_, _), TyTuple | TyNull) => Ok(true)
    (ExpRange, TyRange | TyNull) => Ok(true)
    (ExpFunc(_, _), TyNull) => Ok(true)
    (ExpFunc(None, None), TyFunc(_)) => Ok(true)
    (ExpFunc(exp_params_opt, exp_ret_opt), TyFunc(sig_opt)) =>
      match sig_opt {
        None => Ok(true)
        Some(sig) => {
          let expected_arity : Int32 = match exp_params_opt {
            Some(ps) => ps.length()
            None => 0
          }
          if expected_arity < sig.min_pos_params {
            return Ok(false)
          }
          match sig.max_pos_params {
            Some(max_p) if expected_arity > max_p => return Ok(false)
            _ => ()
          }
          match (exp_params_opt, sig.param_types) {
            (Some(exp_ps), Some(act_ps)) =>
              for i in 0..<exp_ps.length() {
                if i < act_ps.length() {
                  match act_ps[i] {
                    Some(act_p) =>
                      match
                        self.expected_types_compatible(exp_ps[i], act_p, span) {
                        Ok(true) => ()
                        Ok(false) => return Ok(false)
                        Err(e) => return Err(e)
                      }
                    None => ()
                  }
                }
              }
            _ => ()
          }
          match (exp_ret_opt, sig.return_type) {
            (Some(exp_r), Some(act_r)) =>
              self.expected_types_compatible(exp_r, act_r, span)
            _ => Ok(true)
          }
        }
      }
    (ExpRelation, TyRelation | TyInlineTable) => Ok(true)
    _ => Ok(false)
  }
}

///|
/// Active frame-column visibility context used by `infer_static_expr_type` so
/// explicit frame columns shadowing an outer `let` never trigger false positives.
priv enum StaticFrameShadow {
  NoShadow
  SingleFrame(Frame)
  JoinFrames(Frame, Frame)
}

///|
fn StaticFrameShadow::shadows_single(
  self : StaticFrameShadow,
  name : String,
) -> Bool {
  match self {
    NoShadow => false
    SingleFrame(frame) =>
      match frame.find_single(name) {
        FoundSingle(_, _, _) | Ambiguous(_) => true
        _ => false
      }
    JoinFrames(left, right) =>
      match lookup_join_single(left, right, name) {
        FoundSingle(_, _, _) | Ambiguous(_) => true
        _ => false
      }
  }
}

///|
fn Resolver::is_relation_producer_call(
  self : Resolver,
  callee : @syntax.Expr,
  ctx : EvalCtx,
) -> Result[Bool, SemanticError] {
  let callee_u = strip_parens(callee)
  match callee_u.kind {
    Ident(parts) =>
      match self.resolve_env_lookup(ctx.env, parts, callee_u.span) {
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
        ) => Ok(true)
        Ok(Some(_)) => Ok(false)
        Ok(None) =>
          match lookup_transform_name(parts) {
            Some(
              "from"
              | "from_text"
              | "read_csv"
              | "read_parquet"
              | "read_json",
            ) => Ok(true)
            _ => Ok(false)
          }
        Err(e) => Err(e)
      }
    _ => Ok(false)
  }
}

///|
/// Pure read-only static type inference over PRQL AST + `Env` (never calls `lower_expr`,
/// never allocates columns/tables, and never mutates `transforms` or `Frame`).
fn Resolver::infer_static_expr_type(
  self : Resolver,
  expr : @syntax.Expr,
  ctx : EvalCtx,
  shadow : StaticFrameShadow,
  visited_vars : Array[Int32],
  prefer_func~ : Bool = false,
) -> Result[StaticExprType, SemanticError] {
  let u = strip_parens(expr)
  match self.enter_eval_depth(u.span) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let res = self.infer_static_expr_type_inner(
    u,
    ctx,
    shadow,
    visited_vars,
    prefer_func~,
  )
  self.leave_eval_depth()
  res
}

///|
fn Resolver::infer_static_expr_type_inner(
  self : Resolver,
  u_init : @syntax.Expr,
  ctx_init : EvalCtx,
  shadow : StaticFrameShadow,
  visited_vars : Array[Int32],
  prefer_func~ : Bool = false,
) -> Result[StaticExprType, SemanticError] {
  // Iteratively unwrap pure scalar `let` alias chains in O(1) stack depth and 1 eval_depth
  // frame, preserving lexical environments, column shadowing, `this.*`/`that.*` relation
  // scoping, cycle detection, and step accounting.
  let mut u = u_init
  let mut ctx = ctx_init
  let extra_visited : Array[Int32] = []
  while true {
    match u.kind {
      Ident(parts) => {
        if parts.is_empty() {
          return Ok(TyUnknown)
        }
        if parts.length() == 1 {
          let single = parts[0]
          if single == "*" || single == "this" || single == "that" {
            return Ok(TyUnknown)
          }
          match ctx.env.lookup(parts) {
            Some(Param(bound)) => {
              match self.step(u.span) {
                Ok(_) => ()
                Err(e) => return Err(e)
              }
              let next_visited = if extra_visited.is_empty() {
                visited_vars
              } else {
                let merged = visited_vars.copy()
                for id in extra_visited {
                  merged.push(id)
                }
                merged
              }
              let bound_ctx : EvalCtx = {
                env: bound.env,
                active_calls: bound.active_calls,
                active_vars: bound.active_vars,
              }
              return self.infer_static_expr_type(
                bound.expr,
                bound_ctx,
                shadow,
                next_visited,
                prefer_func~,
              )
            }
            Some(CurrentRelation) => return Ok(TyRelation)
            _ => ()
          }
          if shadow.shadows_single(single) {
            return Ok(TyUnknown)
          }
        } else if parts[0] == "this" || parts[0] == "that" {
          return Ok(TyUnknown)
        }
        match self.resolve_env_lookup(ctx.env, parts, u.span) {
          Ok(Some(User(CurrentRelation))) => return Ok(TyRelation)
          Ok(Some(User(Func(_, fname, pos_p, _, ret_ty, _, fenv)))) =>
            return match
              self.infer_func_static_sig(fname, pos_p, ret_ty, fenv, u.span) {
              Ok(sig) => Ok(TyFunc(Some(sig)))
              Err(e) => Err(e)
            }
          Ok(Some(StdBuiltin(spec))) =>
            return if spec.min_args == 0 && spec.max_args == Some(0) {
              Ok(
                expected_to_static_type(
                  std_builtin_static_sig(spec).return_type,
                ),
              )
            } else {
              Ok(TyFunc(Some(std_builtin_static_sig(spec))))
            }
          Ok(Some(StdTransform(tr_name))) =>
            return Ok(TyFunc(Some(std_transform_static_sig(tr_name))))
          Ok(Some(StdCast)) => return Ok(TyFunc(Some(std_cast_static_sig())))
          Ok(Some(User(Var(bid, _, vexpr, vkind, venv, _)))) =>
            if vkind == Into {
              return Ok(TyRelation)
            } else if visited_vars.contains(bid) || extra_visited.contains(bid) {
              return Ok(TyUnknown)
            } else {
              match self.step(u.span) {
                Ok(_) => ()
                Err(e) => return Err(e)
              }
              extra_visited.push(bid)
              u = strip_parens(vexpr)
              ctx = {
                env: venv,
                active_calls: ctx.active_calls,
                active_vars: ctx.active_vars,
              }
              continue
            }
          Ok(Some(User(TypeDef(_, tname, _, _, _)))) =>
            return Err(
              SemanticError::new(
                InvalidArgument,
                "type `\{tname}` cannot be used as a value",
                u.span,
              ),
            )
          Ok(Some(StdType(_))) =>
            return Err(
              SemanticError::new(
                InvalidArgument,
                "type `\{join_parts(parts)}` cannot be used as a value",
                u.span,
              ),
            )
          Err(e) => return Err(e)
          Ok(None) if parts.length() >= 2 =>
            return match lookup_builtin(parts) {
              Some(spec) =>
                if spec.min_args == 0 && spec.max_args == Some(0) {
                  Ok(
                    expected_to_static_type(
                      std_builtin_static_sig(spec).return_type,
                    ),
                  )
                } else {
                  Ok(TyFunc(Some(std_builtin_static_sig(spec))))
                }
              None => Ok(TyUnknown)
            }
          _ => return Ok(TyUnknown)
        }
      }
      _ => break
    }
  }
  let effective_visited = if extra_visited.is_empty() {
    visited_vars
  } else {
    let merged = visited_vars.copy()
    for id in extra_visited {
      merged.push(id)
    }
    merged
  }
  match u.kind {
    Literal(lit) =>
      match lit {
        Int(_) => Ok(TyInt)
        Float(_) => Ok(TyFloat)
        String(_) | RawString(_) => Ok(TyText)
        Bool(_) => Ok(TyBool)
        Date(_) => Ok(TyDate)
        Time(_) => Ok(TyTime)
        Timestamp(_) => Ok(TyTimestamp)
        Null => Ok(TyNull)
        ValueAndUnit(_, _) => Ok(TyUnknown)
      }
    FString(_) => Ok(TyText)
    SString(_) | Param(_) => Ok(TyUnknown)
    Range(_, _) => Ok(TyRange)
    Tuple(_) => Ok(TyTuple)
    Array(items) =>
      if !items.is_empty() && strip_parens(items[0]).kind is Tuple(_) {
        Ok(TyInlineTable)
      } else {
        Ok(TyArray)
      }
    Unary(op, inner) =>
      match op {
        Neg | Pos =>
          match
            self.infer_static_expr_type(inner, ctx, shadow, effective_visited) {
            Ok(TyInt) => Ok(TyInt)
            Ok(TyFloat) => Ok(TyFloat)
            Ok(_) => Ok(TyUnknown)
            Err(e) => Err(e)
          }
        Not | EqSelf => Ok(TyBool)
      }
    Binary(op, _, _) =>
      match op {
        Eq | Ne | Lt | Lte | Gt | Gte | And | Or | RegexSearch => Ok(TyBool)
        _ => Ok(TyUnknown)
      }
    Case(branches) => {
      if branches.is_empty() {
        return Ok(TyUnknown)
      }
      let mut common : StaticExprType? = None
      for br in branches {
        let ty = match
          self.infer_static_expr_type(
            br.value,
            ctx,
            shadow,
            effective_visited,
            prefer_func~,
          ) {
          Ok(t) => t
          Err(e) => return Err(e)
        }
        if ty is TyNull {
          continue
        }
        if ty is TyUnknown {
          return Ok(TyUnknown)
        }
        match common {
          None => common = Some(ty)
          Some(prev) =>
            if !static_expr_types_equal_for_case(prev, ty) {
              return Ok(TyUnknown)
            }
        }
      }
      match common {
        Some(t) => Ok(t)
        None => Ok(TyNull)
      }
    }
    Ident(_) => Ok(TyUnknown)
    FuncCall(callee, args, _) =>
      match self.is_relation_producer_call(callee, ctx) {
        Ok(true) => Ok(TyRelation)
        Ok(false) => {
          let static_ctx : EvalCtx = {
            env: ctx.env,
            active_calls: ctx.active_calls,
            active_vars: effective_visited,
          }
          match self.resolve_callable_inner(callee, static_ctx, shadow, false) {
            Ok(Some(callable)) => {
              let sig = match self.callable_static_sig(callable, u.span) {
                Ok(s) => s
                Err(e) => return Err(e)
              }
              let supplied = args.length()
              let is_partial = match callable {
                UserClosure(_, _, _, _, rem_pos, _, _, _) =>
                  supplied < rem_pos.length()
                StdBuiltinPartial(spec, prev) => {
                  let total = prev.length() + supplied
                  let target_arity = if prefer_func {
                    match spec.max_args {
                      Some(max_n) => max_n
                      None => spec.min_args
                    }
                  } else {
                    spec.min_args
                  }
                  total < target_arity
                }
                StdCastPartial(prev) => prev.length() + supplied < 2
                StdTransformPartial(_, prev_pos, _) =>
                  prev_pos.length() + supplied < sig.min_pos_params
              }
              if is_partial {
                Ok(TyFunc(Some(slice_static_func_sig(sig, supplied))))
              } else {
                Ok(expected_to_static_type(sig.return_type))
              }
            }
            Ok(None) => Ok(TyUnknown)
            Err(e) => Err(e)
          }
        }
        Err(e) => Err(e)
      }
    Pipeline(stages) =>
      if stages.is_empty() {
        Ok(TyUnknown)
      } else if stages.length() >= 2 {
        match self.match_piped_from_text_stage(stages[0], stages[1], ctx) {
          Ok(Some(_)) => Ok(TyRelation)
          Ok(None) =>
            match self.match_piped_read_file_stage(stages[0], stages[1], ctx) {
              Ok(Some(_)) => Ok(TyRelation)
              Ok(None) =>
                match
                  self.infer_static_expr_type(
                    stages[0],
                    ctx,
                    shadow,
                    effective_visited,
                  ) {
                  Ok(TyRelation | TyInlineTable) => Ok(TyRelation)
                  Ok(_) => {
                    // Scalar pipeline `a | f ...`: infer return type of the final stage.
                    let last_u = strip_parens(stages[stages.length() - 1])
                    let (callee, extra_args) = match last_u.kind {
                      FuncCall(c, a, _) => (c, a.length() + 1)
                      Ident(_) | Func(_, _, _, _) => (last_u, 1)
                      _ => return Ok(TyUnknown)
                    }
                    let static_ctx : EvalCtx = {
                      env: ctx.env,
                      active_calls: ctx.active_calls,
                      active_vars: effective_visited,
                    }
                    match
                      self.resolve_callable_inner(
                        callee, static_ctx, shadow, false,
                      ) {
                      Ok(Some(callable)) =>
                        match self.callable_static_sig(callable, last_u.span) {
                          Ok(sig) => {
                            let is_partial = match callable {
                              UserClosure(_, _, _, _, rem_pos, _, _, _) =>
                                extra_args < rem_pos.length()
                              StdBuiltinPartial(spec, prev) => {
                                let total = prev.length() + extra_args
                                let target_arity = if prefer_func {
                                  match spec.max_args {
                                    Some(max_n) => max_n
                                    None => spec.min_args
                                  }
                                } else {
                                  spec.min_args
                                }
                                total < target_arity
                              }
                              StdCastPartial(prev) =>
                                prev.length() + extra_args < 2
                              StdTransformPartial(_, prev_pos, _) =>
                                prev_pos.length() + extra_args <
                                sig.min_pos_params
                            }
                            if is_partial {
                              Ok(
                                TyFunc(
                                  Some(slice_static_func_sig(sig, extra_args)),
                                ),
                              )
                            } else {
                              Ok(expected_to_static_type(sig.return_type))
                            }
                          }
                          Err(e) => Err(e)
                        }
                      Ok(None) => Ok(TyUnknown)
                      Err(e) => Err(e)
                    }
                  }
                  Err(e) => Err(e)
                }
              Err(e) => Err(e)
            }
          Err(e) => Err(e)
        }
      } else {
        match
          self.infer_static_expr_type(
            stages[0],
            ctx,
            shadow,
            effective_visited,
            prefer_func~,
          ) {
          Ok(TyRelation | TyInlineTable) => Ok(TyRelation)
          Ok(other) => Ok(other)
          Err(e) => Err(e)
        }
      }
    Func(pos_p, _, ret_ty, _) =>
      match
        self.infer_func_static_sig("<lambda>", pos_p, ret_ty, ctx.env, u.span) {
        Ok(sig) => Ok(TyFunc(Some(sig)))
        Err(e) => Err(e)
      }
    Assign(_, _) | Paren(_) => Ok(TyUnknown)
  }
}

///|
/// Unwrap parentheses, parameter thunks, and scalar `let` bindings iteratively
/// in O(1) stack depth for structural literal inspection during tuple/array type validation.
fn Resolver::unwrap_structural_expr(
  self : Resolver,
  expr : @syntax.Expr,
  ctx : EvalCtx,
  shadow : StaticFrameShadow,
  visited_vars : Array[Int32],
) -> Result[(@syntax.Expr, EvalCtx), SemanticError] {
  let mut cur_u = strip_parens(expr)
  let mut cur_ctx = ctx
  let extra_visited : Array[Int32] = []
  while true {
    match cur_u.kind {
      Ident(parts) => {
        if parts.is_empty() {
          return Ok((cur_u, cur_ctx))
        }
        if parts.length() == 1 {
          let single = parts[0]
          if single == "*" || single == "this" || single == "that" {
            return Ok((cur_u, cur_ctx))
          }
          match cur_ctx.env.lookup(parts) {
            Some(Param(bound)) => {
              match self.step(cur_u.span) {
                Ok(_) => ()
                Err(e) => return Err(e)
              }
              cur_u = strip_parens(bound.expr)
              cur_ctx = {
                env: bound.env,
                active_calls: bound.active_calls,
                active_vars: bound.active_vars,
              }
              continue
            }
            _ => ()
          }
          if shadow.shadows_single(single) {
            return Ok((cur_u, cur_ctx))
          }
        } else if parts[0] == "this" || parts[0] == "that" {
          return Ok((cur_u, cur_ctx))
        }
        match self.resolve_env_lookup(cur_ctx.env, parts, cur_u.span) {
          Ok(Some(User(Var(bid, _, vexpr, Let, venv, _)))) =>
            if visited_vars.contains(bid) || extra_visited.contains(bid) {
              return Ok((cur_u, cur_ctx))
            } else {
              match self.step(cur_u.span) {
                Ok(_) => ()
                Err(e) => return Err(e)
              }
              extra_visited.push(bid)
              cur_u = strip_parens(vexpr)
              cur_ctx = {
                env: venv,
                active_calls: cur_ctx.active_calls,
                active_vars: cur_ctx.active_vars,
              }
              continue
            }
          Ok(_) => return Ok((cur_u, cur_ctx))
          Err(e) => return Err(e)
        }
      }
      _ => return Ok((cur_u, cur_ctx))
    }
  }
  Ok((cur_u, cur_ctx))
}

///|
/// Recursively validate literal tuple fields and array elements against structural
/// `ExpectedParamType` annotations (`{a = int, b = text}`, `[int]`, `[{a = int}]`).
fn Resolver::validate_expr_against_expected(
  self : Resolver,
  fname : String,
  param_label : String,
  raw_ty_label_opt : String?,
  expected : ExpectedParamType,
  expr : @syntax.Expr,
  ctx : EvalCtx,
  shadow : StaticFrameShadow,
) -> Result[Unit, SemanticError] {
  let prefer_func = unwrap_expected_alias(expected) is ExpFunc(_)
  let actual = match
    self.infer_static_expr_type(expr, ctx, shadow, [], prefer_func~) {
    Ok(t) => t
    Err(e) => return Err(e)
  }
  let matches = match self.static_type_matches(expected, actual, expr.span) {
    Ok(m) => m
    Err(e) => return Err(e)
  }
  if !matches {
    let exp_diag = format_expected_type_diag(raw_ty_label_opt, expected)
    return Err(
      SemanticError::new(
        InvalidArgument,
        "function `\{fname}`, \{param_label} expected type \{exp_diag}, but found type `\{actual.as_str()}`",
        expr.span,
      ),
    )
  }
  match unwrap_expected_alias(expected) {
    ExpTuple(Some(expected_fields), has_wc) => {
      let (u, u_ctx) = match
        self.unwrap_structural_expr(expr, ctx, shadow, []) {
        Ok(pair) => pair
        Err(e) => return Err(e)
      }
      match u.kind {
        Tuple(items) => {
          let required_len = expected_fields.length()
          if !has_wc && items.length() != required_len {
            let exp_diag = format_expected_type_diag(raw_ty_label_opt, expected)
            return Err(
              SemanticError::new(
                InvalidArgument,
                "function `\{fname}`, \{param_label} expected type \{exp_diag} with \{required_len} element(s), but found tuple with \{items.length()} element(s)",
                u.span,
              ),
            )
          }
          if has_wc && items.length() < required_len {
            let exp_diag = format_expected_type_diag(raw_ty_label_opt, expected)
            return Err(
              SemanticError::new(
                InvalidArgument,
                "function `\{fname}`, \{param_label} expected type \{exp_diag} with at least \{required_len} element(s), but found tuple with \{items.length()} element(s)",
                u.span,
              ),
            )
          }
          for idx in 0..<required_len {
            let (fname_opt, fty) = expected_fields[idx]
            let val = match strip_parens(items[idx]).kind {
              Assign(_, v) => v
              _ => items[idx]
            }
            let item_label = match fname_opt {
              Some(field_name) => "\{param_label} field `\{field_name}`"
              None => "\{param_label} element \{idx}"
            }
            match
              self.validate_expr_against_expected(
                fname,
                item_label,
                None,
                fty,
                val,
                u_ctx,
                shadow,
              ) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
          }
          Ok(())
        }
        _ => Ok(())
      }
    }
    ExpArray(Some(elem_ty)) => {
      let (u, u_ctx) = match
        self.unwrap_structural_expr(expr, ctx, shadow, []) {
        Ok(pair) => pair
        Err(e) => return Err(e)
      }
      match u.kind {
        Array(items) => {
          for item in items {
            match
              self.validate_expr_against_expected(
                fname,
                "\{param_label} element",
                None,
                elem_ty,
                item,
                u_ctx,
                shadow,
              ) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
          }
          Ok(())
        }
        _ => Ok(())
      }
    }
    _ => Ok(())
  }
}

///|
/// Validate a single annotated function parameter against a resolved `StaticExprType`.
fn Resolver::validate_param_static_type(
  self : Resolver,
  fname : String,
  param : @syntax.FuncParam,
  closure_env : Env,
  actual : StaticExprType,
  arg_span : @syntax.Span,
) -> Result[Unit, SemanticError] {
  match param.ty {
    None => Ok(())
    Some(ty_name) => {
      let expected = match
        self.resolve_param_expected_type(fname, param, ty_name, closure_env) {
        Ok(t) => t
        Err(e) => return Err(e)
      }
      match self.static_type_matches(expected, actual, arg_span) {
        Ok(true) => Ok(())
        Ok(false) => {
          let exp_diag = format_expected_type_diag(Some(ty_name), expected)
          Err(
            SemanticError::new(
              InvalidArgument,
              "function `\{fname}`, param `\{param.name}` expected type \{exp_diag}, but found type `\{actual.as_str()}`",
              arg_span,
            ),
          )
        }
        Err(e) => Err(e)
      }
    }
  }
}

///|
/// Validate a single annotated function parameter against an expression thunk
/// (resolving type annotations in `closure_env` first, and skipping inference when unannotated).
fn Resolver::validate_param_expr_type(
  self : Resolver,
  fname : String,
  param : @syntax.FuncParam,
  closure_env : Env,
  expr : @syntax.Expr,
  ctx : EvalCtx,
  shadow : StaticFrameShadow,
) -> Result[Unit, SemanticError] {
  match param.ty {
    None => Ok(())
    Some(ty_name) => {
      let expected = match
        self.resolve_param_expected_type(fname, param, ty_name, closure_env) {
        Ok(t) => t
        Err(e) => return Err(e)
      }
      self.validate_expr_against_expected(
        fname,
        "param `\{param.name}`",
        Some(ty_name),
        expected,
        expr,
        ctx,
        shadow,
      )
    }
  }
}

///|
/// Validate all annotated positional and named parameters of a user function call.
fn Resolver::validate_func_param_types(
  self : Resolver,
  fname : String,
  pos_params : Array[@syntax.FuncParam],
  pos_args : Array[BoundExpr],
  has_piped_relation : Bool,
  named_params : Array[@syntax.FuncParam],
  provided_named : Map[String, @syntax.Expr],
  caller_ctx : EvalCtx,
  closure_env : Env,
  body_calls : Array[Int32],
  shadow : StaticFrameShadow,
  call_span : @syntax.Span,
) -> Result[Unit, SemanticError] {
  for i in 0..<pos_args.length() {
    let arg = pos_args[i]
    let arg_ctx : EvalCtx = {
      env: arg.env,
      active_calls: arg.active_calls,
      active_vars: arg.active_vars,
    }
    match
      self.validate_param_expr_type(
        fname,
        pos_params[i],
        closure_env,
        arg.expr,
        arg_ctx,
        shadow,
      ) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
  }
  if has_piped_relation {
    let last_param = pos_params[pos_params.length() - 1]
    match
      self.validate_param_static_type(
        fname,
        last_param,
        closure_env,
        TyRelation,
        call_span,
      ) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
  }
  for np in named_params {
    match provided_named.get(np.name) {
      Some(val_expr) =>
        match
          self.validate_param_expr_type(
            fname, np, closure_env, val_expr, caller_ctx, shadow,
          ) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
      None =>
        match np.default_value {
          Some(def_expr) => {
            let def_ctx : EvalCtx = {
              env: closure_env,
              active_calls: body_calls,
              active_vars: caller_ctx.active_vars,
            }
            match
              self.validate_param_expr_type(
                fname, np, closure_env, def_expr, def_ctx, shadow,
              ) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
          }
          None => ()
        }
    }
  }
  Ok(())
}
