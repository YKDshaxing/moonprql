///|
/// Return `true` if `expr` contains a raw `SString` directly, via an inlined compute,
/// or via a CTE/table column in `sstring_source_cids` (monotonic visited set).
fn expr_contains_opaque_sstring(
  expr : @rq.Expr,
  bindings : Map[Int32, ColBinding],
  sstring_source_cids : Map[Int32, Bool],
  visiting : Array[Int32],
) -> Bool {
  let visited : Map[Int32, Bool] = Map([])
  for v in visiting {
    visited.set(v, true)
  }
  expr_contains_opaque_sstring_memo(
    expr, bindings, sstring_source_cids, visited,
  )
}

///|
fn expr_contains_opaque_sstring_memo(
  expr : @rq.Expr,
  bindings : Map[Int32, ColBinding],
  sstring_source_cids : Map[Int32, Bool],
  visited : Map[Int32, Bool],
) -> Bool {
  match expr.kind {
    SString(_) => true
    Literal(_) | Param(_) => false
    ColumnRef(cid) =>
      if sstring_source_cids.contains(cid) {
        true
      } else if visited.contains(cid) {
        false
      } else {
        match bindings.get(cid) {
          Some(Inline(inner)) => {
            visited.set(cid, true)
            expr_contains_opaque_sstring_memo(
              inner, bindings, sstring_source_cids, visited,
            )
          }
          Some(InlineWindow(comp)) => {
            visited.set(cid, true)
            let mut found = expr_contains_opaque_sstring_memo(
              comp.expr,
              bindings,
              sstring_source_cids,
              visited,
            )
            if !found {
              match comp.window {
                Some(win) => {
                  for pcid in win.partition {
                    if expr_contains_opaque_sstring_memo(
                        { kind: ColumnRef(pcid), span: comp.span, },
                        bindings,
                        sstring_source_cids,
                        visited,
                      ) {
                      found = true
                      break
                    }
                  }
                  if !found {
                    for cs in win.sort {
                      if expr_contains_opaque_sstring_memo(
                          { kind: ColumnRef(cs.column), span: comp.span, },
                          bindings,
                          sstring_source_cids,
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
          Some(Source(_, _)) | None => false
        }
      }
    Unary(_, inner) | Cast(inner, _) =>
      expr_contains_opaque_sstring_memo(
        inner, bindings, sstring_source_cids, visited,
      )
    Binary(_, lhs, rhs) =>
      expr_contains_opaque_sstring_memo(
        lhs, bindings, sstring_source_cids, visited,
      ) ||
      expr_contains_opaque_sstring_memo(
        rhs, bindings, sstring_source_cids, visited,
      )
    BuiltinCall(_, args) | Array(args) => {
      for a in args {
        if expr_contains_opaque_sstring_memo(
            a, bindings, sstring_source_cids, visited,
          ) {
          return true
        }
      }
      false
    }
    Case(branches, otherwise) => {
      for br in branches {
        let (c, v) = br
        if expr_contains_opaque_sstring_memo(
            c, bindings, sstring_source_cids, visited,
          ) ||
          expr_contains_opaque_sstring_memo(
            v, bindings, sstring_source_cids, visited,
          ) {
          return true
        }
      }
      match otherwise {
        Some(o) =>
          expr_contains_opaque_sstring_memo(
            o, bindings, sstring_source_cids, visited,
          )
        None => false
      }
    }
    FString(parts) => {
      for p in parts {
        match p {
          Literal(_) => ()
          Expr(e, _) =>
            if expr_contains_opaque_sstring_memo(
                e, bindings, sstring_source_cids, visited,
              ) {
              return true
            }
        }
      }
      false
    }
    Range(s_opt, e_opt) => {
      let s_hit = match s_opt {
        Some(s) =>
          expr_contains_opaque_sstring_memo(
            s, bindings, sstring_source_cids, visited,
          )
        None => false
      }
      let e_hit = match e_opt {
        Some(e) =>
          expr_contains_opaque_sstring_memo(
            e, bindings, sstring_source_cids, visited,
          )
        None => false
      }
      s_hit || e_hit
    }
  }
}

///|
/// Return `true` only when `expr` is statically guaranteed to produce a strict
/// 3-valued boolean (`TRUE`/`FALSE`/`NULL` in predicate context, or `{0, 1, NULL}` in scalar context).
fn expr_is_known_boolean(
  expr : @rq.Expr,
  bindings : Map[Int32, ColBinding],
  visiting : Array[Int32],
) -> Bool {
  let visiting_map : Map[Int32, Bool] = Map([])
  for v in visiting {
    visiting_map.set(v, true)
  }
  expr_is_known_boolean_memo(expr, bindings, visiting_map, Map([]), [false])
}

///|
fn expr_is_known_boolean_memo(
  expr : @rq.Expr,
  bindings : Map[Int32, ColBinding],
  visiting : Map[Int32, Bool],
  memo : Map[Int32, Bool],
  hit_cycle : Array[Bool],
) -> Bool {
  match expr.kind {
    Literal(Bool(_)) | Unary(Not, _) => true
    Binary(Eq | Ne | Lt | Lte | Gt | Gte | And | Or | In | RegexSearch, _, _) =>
      true
    BuiltinCall(name, _) =>
      match name {
        "std.in"
        | "std.regex"
        | "std.text.contains"
        | "std.text.starts_with"
        | "std.text.ends_with"
        | "std.any"
        | "std.every" => true
        _ => false
      }
    Cast(_, ty) => {
      let lower = ascii_to_lower(ty)
      lower == "bool" || lower == "boolean"
    }
    ColumnRef(cid) => {
      match memo.get(cid) {
        Some(v) => return v
        None => ()
      }
      if visiting.contains(cid) {
        hit_cycle[0] = true
        false
      } else {
        match bindings.get(cid) {
          Some(Inline(inner)) => {
            let prev_cycle = hit_cycle[0]
            hit_cycle[0] = false
            visiting.set(cid, true)
            let res = expr_is_known_boolean_memo(
              inner, bindings, visiting, memo, hit_cycle,
            )
            visiting.remove(cid)
            if !hit_cycle[0] {
              memo.set(cid, res)
            }
            hit_cycle[0] = prev_cycle || hit_cycle[0]
            res
          }
          _ => false
        }
      }
    }
    Case(branches, otherwise) => {
      if branches.is_empty() {
        return match otherwise {
          Some(o) =>
            expr_is_known_boolean_memo(o, bindings, visiting, memo, hit_cycle)
          None => false
        }
      }
      for br in branches {
        let (_, v) = br
        if !(is_null_literal(v) ||
          expr_is_known_boolean_memo(v, bindings, visiting, memo, hit_cycle)) {
          return false
        }
      }
      match otherwise {
        Some(o) =>
          is_null_literal(o) ||
          expr_is_known_boolean_memo(o, bindings, visiting, memo, hit_cycle)
        None => true
      }
    }
    _ => false
  }
}

///|
/// Return `true` when `expr` renders as a strictly 2-valued SQL predicate (`IS NULL` / `IS NOT NULL`)
/// that never evaluates to `UNKNOWN`, so `CASE WHEN p THEN 1 ELSE 0 END` evaluates `p` strictly once.
fn expr_is_two_valued_pred(expr : @rq.Expr, dialect : Dialect) -> Bool {
  match expr.kind {
    Binary(Eq | Ne, l, r) => is_null_literal(l) || is_null_literal(r)
    BuiltinCall("std.text.contains", [sub, _]) if dialect == Mssql =>
      sub.kind is Literal(String("")) || sub.kind is Literal(RawString(""))
    _ => false
  }
}

///|
/// Monotonic static SQL type lattice used for Oracle `as bool` validation.
/// Absence from the fixed-point map (`None`) represents `Bottom` (unresolved dependency),
/// cleanly separated from `Numeric` and `Unknown` (external table columns / params / `SString`),
/// preventing premature non-monotonic classification in multi-pass fixed-point propagation.
#derive(Eq)
priv enum OracleStaticType {
  NullOnly
  Numeric
  DateKind
  TimestampKind
  IntervalKind
  TemporalNonNumeric
  OtherNonNumeric
  Unknown
}

///|
fn is_oracle_non_numeric_type(ty : OracleStaticType) -> Bool {
  match ty {
    DateKind
    | TimestampKind
    | IntervalKind
    | TemporalNonNumeric
    | OtherNonNumeric => true
    NullOnly | Numeric | Unknown => false
  }
}

///|
/// Join two resolved `OracleStaticType` values (used by `Case`, `Coalesce`, `SetOp`, `Loop`,
/// and multi-row `Literal` tables). Non-numeric branches win over `Unknown`/`Numeric` so
/// invalid `COALESCE(x, 'abc')` and `CASE ... THEN 'abc' ELSE 1 END` remain rejected.
fn join_oracle_static_type(
  a : OracleStaticType,
  b : OracleStaticType,
) -> OracleStaticType {
  if a == b {
    return a
  }
  match (a, b) {
    (NullOnly, x) | (x, NullOnly) => x
    (Numeric, Unknown) | (Unknown, Numeric) => Unknown
    // In Oracle, `COALESCE(col, DATE '...')` / `CASE ... THEN DATE '...'` constrains the
    // expression result type to that temporal/non-numeric type.
    (Unknown, DateKind) | (DateKind, Unknown) => DateKind
    (Unknown, TimestampKind) | (TimestampKind, Unknown) => TimestampKind
    (Unknown, IntervalKind) | (IntervalKind, Unknown) => IntervalKind
    (Unknown, TemporalNonNumeric) | (TemporalNonNumeric, Unknown) =>
      TemporalNonNumeric
    (Unknown, OtherNonNumeric) | (OtherNonNumeric, Unknown) => OtherNonNumeric
    (DateKind, TimestampKind)
    | (TimestampKind, DateKind)
    | (DateKind, TemporalNonNumeric)
    | (TemporalNonNumeric, DateKind)
    | (TimestampKind, TemporalNonNumeric)
    | (TemporalNonNumeric, TimestampKind) => TemporalNonNumeric
    _ => OtherNonNumeric
  }
}

///|
/// Classify `expr` into `OracleStaticType?`.
/// - When `resolve_missing_as_unknown == false` (fixed-point analysis), unresolved `ColumnRef`s
///   return `None` (`Bottom`) and compound expressions stay `None` until dependencies resolve.
/// - When `resolve_missing_as_unknown == true` (final `Cast` check), any unmapped `ColumnRef`
///   falls back to `Some(Unknown)` so unknown external columns remain compatible.
/// Follows Oracle 19c Datetime Arithmetic Matrix (Table 2-5):
/// - `DATE ± INTERVAL`, `DATE ± NUMBER`, `NUMBER + DATE` -> `DateKind`
/// - `DATE - DATE` -> `Numeric`
/// - `TIMESTAMP + NUMBER`, `NUMBER + TIMESTAMP`, `TIMESTAMP - NUMBER` -> `DateKind`
/// - `TIMESTAMP ± INTERVAL`, `INTERVAL + TIMESTAMP` -> `TimestampKind`
/// - `TIMESTAMP - TIMESTAMP`, `TIMESTAMP - DATE`, `DATE - TIMESTAMP` -> `IntervalKind`
/// - `INTERVAL ± INTERVAL`, `±INTERVAL`, `INTERVAL * NUMBER`, `NUMBER * INTERVAL`, `INTERVAL / NUMBER` -> `IntervalKind`
fn classify_oracle_static_type(
  expr : @rq.Expr,
  bindings : Map[Int32, ColBinding],
  col_types : Map[Int32, OracleStaticType],
  visiting : Array[Int32],
  resolve_missing_as_unknown : Bool,
) -> OracleStaticType? {
  let visiting_map : Map[Int32, Bool] = Map([])
  for v in visiting {
    visiting_map.set(v, true)
  }
  classify_oracle_static_type_memo(
    expr,
    bindings,
    col_types,
    visiting_map,
    Map([]),
    [false],
    resolve_missing_as_unknown,
  )
}

///|
fn classify_oracle_static_type_memo(
  expr : @rq.Expr,
  bindings : Map[Int32, ColBinding],
  col_types : Map[Int32, OracleStaticType],
  visiting : Map[Int32, Bool],
  memo : Map[Int32, OracleStaticType?],
  hit_cycle : Array[Bool],
  resolve_missing_as_unknown : Bool,
) -> OracleStaticType? {
  match expr.kind {
    Literal(Int(_)) | Literal(Float(_)) | Literal(Bool(_)) => Some(Numeric)
    Literal(Null) => Some(NullOnly)
    Literal(Date(_)) => Some(DateKind)
    Literal(Timestamp(_)) => Some(TimestampKind)
    Literal(ValueAndUnit(_, _)) => Some(IntervalKind)
    Literal(String(_))
    | Literal(RawString(_))
    | Literal(Time(_))
    | FString(_) => Some(OtherNonNumeric)
    Param(_) | SString(_) => Some(Unknown)
    Cast(_, ty) =>
      match ascii_to_lower(ty) {
        "date" => Some(DateKind)
        "timestamp" => Some(TimestampKind)
        "text"
        | "string"
        | "varchar"
        | "char"
        | "character"
        | "time"
        | "blob"
        | "bytes" => Some(OtherNonNumeric)
        _ => Some(Numeric)
      }
    Unary(Not, _) => Some(Numeric)
    Unary(Neg | Pos, inner) =>
      match
        classify_oracle_static_type_memo(
          inner, bindings, col_types, visiting, memo, hit_cycle, resolve_missing_as_unknown,
        ) {
        None => None
        Some(Numeric | NullOnly) => Some(Numeric)
        Some(Unknown) => Some(Unknown)
        Some(IntervalKind) => Some(IntervalKind)
        Some(_) => Some(OtherNonNumeric)
      }
    Binary(op, lhs, rhs) =>
      match op {
        Eq
        | Ne
        | Lt
        | Lte
        | Gt
        | Gte
        | And
        | Or
        | In
        | RegexSearch
        | DivInt
        | Mod
        | Pow => Some(Numeric)
        Coalesce => {
          let lk = match
            classify_oracle_static_type_memo(
              lhs, bindings, col_types, visiting, memo, hit_cycle, resolve_missing_as_unknown,
            ) {
            Some(v) => v
            None => return None
          }
          let rk = match
            classify_oracle_static_type_memo(
              rhs, bindings, col_types, visiting, memo, hit_cycle, resolve_missing_as_unknown,
            ) {
            Some(v) => v
            None => return None
          }
          Some(join_oracle_static_type(lk, rk))
        }
        Add => {
          let lk = match
            classify_oracle_static_type_memo(
              lhs, bindings, col_types, visiting, memo, hit_cycle, resolve_missing_as_unknown,
            ) {
            Some(v) => v
            None => return None
          }
          let rk = match
            classify_oracle_static_type_memo(
              rhs, bindings, col_types, visiting, memo, hit_cycle, resolve_missing_as_unknown,
            ) {
            Some(v) => v
            None => return None
          }
          match (lk, rk) {
            (NullOnly, k) | (k, NullOnly) => Some(k)
            (Numeric, Numeric) => Some(Numeric)
            (Numeric, Unknown) | (Unknown, Numeric) | (Unknown, Unknown) =>
              Some(Unknown)
            (DateKind, Numeric)
            | (Numeric, DateKind)
            | (DateKind, IntervalKind)
            | (IntervalKind, DateKind)
            | (DateKind, Unknown)
            | (Unknown, DateKind) => Some(DateKind)
            // Oracle 19c Table 2-5: TIMESTAMP + NUMBER and NUMBER + TIMESTAMP return DATE.
            (TimestampKind, Numeric) | (Numeric, TimestampKind) =>
              Some(DateKind)
            (TimestampKind, IntervalKind) | (IntervalKind, TimestampKind) =>
              Some(TimestampKind)
            (TimestampKind, Unknown) | (Unknown, TimestampKind) =>
              Some(TemporalNonNumeric)
            (TemporalNonNumeric, Numeric | IntervalKind | Unknown)
            | (Numeric | IntervalKind | Unknown, TemporalNonNumeric) =>
              Some(TemporalNonNumeric)
            (IntervalKind, IntervalKind) => Some(IntervalKind)
            // Unknown + INTERVAL yields DATE/TIMESTAMP/INTERVAL (never numeric, but may later subtract DATE).
            (IntervalKind, Unknown) | (Unknown, IntervalKind) =>
              Some(TemporalNonNumeric)
            _ => Some(OtherNonNumeric)
          }
        }
        Sub => {
          let lk = match
            classify_oracle_static_type_memo(
              lhs, bindings, col_types, visiting, memo, hit_cycle, resolve_missing_as_unknown,
            ) {
            Some(v) => v
            None => return None
          }
          let rk = match
            classify_oracle_static_type_memo(
              rhs, bindings, col_types, visiting, memo, hit_cycle, resolve_missing_as_unknown,
            ) {
            Some(v) => v
            None => return None
          }
          match (lk, rk) {
            (NullOnly, k) | (k, NullOnly) => Some(k)
            (Numeric, Numeric) => Some(Numeric)
            (Numeric, Unknown) | (Unknown, Numeric) | (Unknown, Unknown) =>
              Some(Unknown)
            // Oracle 19c Table 2-5: DATE - DATE returns NUMBER (elapsed days).
            (DateKind, DateKind) => Some(Numeric)
            (DateKind, Numeric) | (DateKind, IntervalKind) => Some(DateKind)
            // Unknown operand could be a DATE column -> DATE - DATE = NUMBER; allow.
            (DateKind, Unknown) | (Unknown, DateKind) => Some(Unknown)
            // Oracle 19c Table 2-5: TIMESTAMP - NUMBER returns DATE.
            (TimestampKind, Numeric) => Some(DateKind)
            (TimestampKind, IntervalKind) => Some(TimestampKind)
            (TimestampKind, TimestampKind)
            | (TimestampKind, DateKind)
            | (DateKind, TimestampKind) => Some(IntervalKind)
            (TimestampKind, Unknown) => Some(TemporalNonNumeric)
            (TemporalNonNumeric, DateKind)
            | (DateKind, TemporalNonNumeric)
            | (TemporalNonNumeric, TemporalNonNumeric)
            | (TemporalNonNumeric, Unknown)
            | (Unknown, TemporalNonNumeric) => Some(Unknown)
            (TemporalNonNumeric, Numeric | IntervalKind) =>
              Some(TemporalNonNumeric)
            (IntervalKind, IntervalKind) => Some(IntervalKind)
            (Unknown, IntervalKind) => Some(TemporalNonNumeric)
            _ => Some(OtherNonNumeric)
          }
        }
        Mul => {
          let lk = match
            classify_oracle_static_type_memo(
              lhs, bindings, col_types, visiting, memo, hit_cycle, resolve_missing_as_unknown,
            ) {
            Some(v) => v
            None => return None
          }
          let rk = match
            classify_oracle_static_type_memo(
              rhs, bindings, col_types, visiting, memo, hit_cycle, resolve_missing_as_unknown,
            ) {
            Some(v) => v
            None => return None
          }
          match (lk, rk) {
            (NullOnly, k) | (k, NullOnly) => Some(k)
            (Numeric, Numeric) => Some(Numeric)
            (Numeric, Unknown) | (Unknown, Numeric) | (Unknown, Unknown) =>
              Some(Unknown)
            (IntervalKind, Numeric)
            | (Numeric, IntervalKind)
            | (IntervalKind, Unknown)
            | (Unknown, IntervalKind) => Some(IntervalKind)
            _ => Some(OtherNonNumeric)
          }
        }
        DivFloat => {
          let lk = match
            classify_oracle_static_type_memo(
              lhs, bindings, col_types, visiting, memo, hit_cycle, resolve_missing_as_unknown,
            ) {
            Some(v) => v
            None => return None
          }
          let rk = match
            classify_oracle_static_type_memo(
              rhs, bindings, col_types, visiting, memo, hit_cycle, resolve_missing_as_unknown,
            ) {
            Some(v) => v
            None => return None
          }
          match (lk, rk) {
            (NullOnly, k) | (k, NullOnly) => Some(k)
            (Numeric, Numeric) => Some(Numeric)
            (Numeric, Unknown) | (Unknown, Numeric) | (Unknown, Unknown) =>
              Some(Unknown)
            (IntervalKind, Numeric) | (IntervalKind, Unknown) =>
              Some(IntervalKind)
            _ => Some(OtherNonNumeric)
          }
        }
      }
    Case(branches, otherwise) => {
      let mut acc : OracleStaticType? = None
      for br in branches {
        let (_, v) = br
        let vk = match
          classify_oracle_static_type_memo(
            v, bindings, col_types, visiting, memo, hit_cycle, resolve_missing_as_unknown,
          ) {
          Some(k) => k
          None => return None
        }
        acc = match acc {
          None => Some(vk)
          Some(prev) => Some(join_oracle_static_type(prev, vk))
        }
      }
      match otherwise {
        Some(o) => {
          let ok = match
            classify_oracle_static_type_memo(
              o, bindings, col_types, visiting, memo, hit_cycle, resolve_missing_as_unknown,
            ) {
            Some(k) => k
            None => return None
          }
          match acc {
            None => Some(ok)
            Some(prev) => Some(join_oracle_static_type(prev, ok))
          }
        }
        None =>
          match acc {
            Some(prev) => Some(prev)
            None => Some(NullOnly)
          }
      }
    }
    BuiltinCall(name, args) =>
      match name {
        "std.date.to_text"
        | "std.concat"
        | "std.text.lower"
        | "std.text.upper"
        | "std.text.ltrim"
        | "std.text.rtrim"
        | "std.text.trim"
        | "std.text.extract"
        | "std.text.replace" => Some(OtherNonNumeric)
        "std.count"
        | "std.sum"
        | "std.average"
        | "std.stddev"
        | "std.any"
        | "std.every"
        | "std.row_number"
        | "std.rank"
        | "std.rank_dense"
        | "std.text.length"
        | "std.text.contains"
        | "std.text.starts_with"
        | "std.text.ends_with"
        | "std.in"
        | "std.regex"
        | "std.math.abs"
        | "std.math.floor"
        | "std.math.ceil"
        | "std.math.round"
        | "std.math.sqrt"
        | "std.math.ln"
        | "std.math.log10"
        | "std.math.exp"
        | "std.math.pow"
        | "std.math.cos"
        | "std.math.sin"
        | "std.math.tan"
        | "std.math.acos"
        | "std.math.asin"
        | "std.math.atan"
        | "std.math.degrees"
        | "std.math.radians"
        | "std.math.pi"
        | "std.math.log" => Some(Numeric)
        "std.min" | "std.max" | "std.first" | "std.last" =>
          if args.length() == 1 {
            classify_oracle_static_type_memo(
              args[0],
              bindings,
              col_types,
              visiting,
              memo,
              hit_cycle,
              resolve_missing_as_unknown,
            )
          } else {
            Some(Unknown)
          }
        "std.lag" | "std.lead" =>
          if args.length() == 2 {
            classify_oracle_static_type_memo(
              args[1],
              bindings,
              col_types,
              visiting,
              memo,
              hit_cycle,
              resolve_missing_as_unknown,
            )
          } else {
            Some(Unknown)
          }
        _ => Some(Unknown)
      }
    ColumnRef(cid) =>
      match col_types.get(cid) {
        Some(k) => Some(k)
        None =>
          match memo.get(cid) {
            Some(cached) => cached
            None =>
              if visiting.contains(cid) {
                hit_cycle[0] = true
                if resolve_missing_as_unknown {
                  Some(Unknown)
                } else {
                  None
                }
              } else {
                match bindings.get(cid) {
                  Some(Inline(inner)) => {
                    let prev_cycle = hit_cycle[0]
                    hit_cycle[0] = false
                    visiting.set(cid, true)
                    let res = classify_oracle_static_type_memo(
                      inner, bindings, col_types, visiting, memo, hit_cycle, resolve_missing_as_unknown,
                    )
                    visiting.remove(cid)
                    if !hit_cycle[0] {
                      memo.set(cid, res)
                    }
                    hit_cycle[0] = prev_cycle || hit_cycle[0]
                    res
                  }
                  Some(InlineWindow(comp)) => {
                    let prev_cycle = hit_cycle[0]
                    hit_cycle[0] = false
                    visiting.set(cid, true)
                    let res = classify_oracle_static_type_memo(
                      comp.expr,
                      bindings,
                      col_types,
                      visiting,
                      memo,
                      hit_cycle,
                      resolve_missing_as_unknown,
                    )
                    visiting.remove(cid)
                    if !hit_cycle[0] {
                      memo.set(cid, res)
                    }
                    hit_cycle[0] = prev_cycle || hit_cycle[0]
                    res
                  }
                  _ =>
                    if resolve_missing_as_unknown {
                      Some(Unknown)
                    } else {
                      None
                    }
                }
              }
          }
      }
    Array(_) | Range(_, _) => Some(OtherNonNumeric)
  }
}

///|
/// Return `true` when `expr` is statically a non-numeric / non-boolean value that cannot
/// safely undergo Oracle numeric boolean normalization (`ABS(SIGN(...))`).
fn expr_is_statically_non_numeric_for_oracle_bool(
  expr : @rq.Expr,
  bindings : Map[Int32, ColBinding],
  non_numeric_cids : Map[Int32, OracleStaticType],
  visiting : Array[Int32],
) -> Bool {
  match
    classify_oracle_static_type(
      expr, bindings, non_numeric_cids, visiting, true,
    ) {
    Some(ty) => is_oracle_non_numeric_type(ty)
    None => false
  }
}

///|
/// Reject any expression containing an opaque `SString` (directly, via inline compute,
/// or via `sstring_source_cids`) when the lowered SQL expression evaluates it multiple times.
fn reject_duplicated_opaque_sstring(
  exprs : Array[@rq.Expr],
  op_label : String,
  span : @syntax.Span,
  ctx : ExprRenderCtx,
) -> Result[Unit, SqlError] {
  for e in exprs {
    if expr_contains_opaque_sstring(e, ctx.bindings, ctx.sstring_source_cids, []) {
      return Err(
        SqlError::new(
          UnsupportedFeature,
          "cannot evaluate an opaque s-string expression multiple times for `\{op_label}` in `\{ctx.dialect.as_str()}`",
          span,
          hint="avoid volatile `s\"...\"` inside arguments that SQL lowering evaluates more than once",
        ),
      )
    }
  }
  Ok(())
}

///|
/// Recursively collect every `ColumnRef(cid)` referenced anywhere inside `expr`
/// (covering all `@rq.ExprKind` variants including `Case`, `SString`, `FString`, `Array`, and `Range`).
fn collect_expr_cids(
  expr : @rq.Expr,
  out : Array[Int32],
  seen : Map[Int32, Bool],
) -> Unit {
  match expr.kind {
    ColumnRef(cid) =>
      if !seen.contains(cid) {
        seen.set(cid, true)
        out.push(cid)
      }
    Literal(_) | Param(_) => ()
    Unary(_, inner) => collect_expr_cids(inner, out, seen)
    Binary(_, lhs, rhs) => {
      collect_expr_cids(lhs, out, seen)
      collect_expr_cids(rhs, out, seen)
    }
    BuiltinCall(_, args) =>
      for a in args {
        collect_expr_cids(a, out, seen)
      }
    Cast(inner, _) => collect_expr_cids(inner, out, seen)
    Case(branches, otherwise) => {
      for br in branches {
        let (cond, val) = br
        collect_expr_cids(cond, out, seen)
        collect_expr_cids(val, out, seen)
      }
      match otherwise {
        Some(o) => collect_expr_cids(o, out, seen)
        None => ()
      }
    }
    SString(parts) | FString(parts) =>
      for p in parts {
        match p {
          Literal(_) => ()
          Expr(e, _) => collect_expr_cids(e, out, seen)
        }
      }
    Array(items) =>
      for it in items {
        collect_expr_cids(it, out, seen)
      }
    Range(start_opt, end_opt) => {
      match start_opt {
        Some(s) => collect_expr_cids(s, out, seen)
        None => ()
      }
      match end_opt {
        Some(e) => collect_expr_cids(e, out, seen)
        None => ()
      }
    }
  }
}

///|
/// Saturating positive Int32 multiplication for AST reference-weight accumulation.
fn sat_mul_pos(a : Int32, b : Int32) -> Int32 {
  if a <= 0 || b <= 0 {
    return 0
  }
  let cap : Int32 = 1_000_000
  if a >= cap / b {
    cap
  } else {
    a * b
  }
}

///|
/// Saturating positive Int32 addition for AST reference-weight accumulation.
fn sat_add_pos(a : Int32, b : Int32) -> Int32 {
  let cap : Int32 = 1_000_000
  if a >= cap - b {
    cap
  } else {
    a + b
  }
}

///|
/// Count weighted SQL-expansion `ColumnRef(cid)` occurrences in an `@rq.Expr` for `dialect`,
/// accounting for built-in expansions and 3-valued scalar boolean wrappers (`Mssql`/`Oracle`)
/// that evaluate an argument multiple times.
fn count_expr_cid_refs_weighted_ctx(
  expr : @rq.Expr,
  dialect : Dialect,
  in_pred : Bool,
  weight : Int32,
  counts : Map[Int32, Int32],
) -> Unit {
  if weight <= 0 {
    return
  }
  match expr.kind {
    ColumnRef(cid) => {
      let prev = counts.get(cid).unwrap_or(0)
      counts.set(cid, sat_add_pos(prev, weight))
    }
    Literal(_) | Param(_) => ()
    Unary(Not, inner) => {
      let eff_w = if !in_pred && dialect_lacks_bool_expr(dialect) {
        sat_mul_pos(weight, 2)
      } else {
        weight
      }
      count_expr_cid_refs_weighted_ctx(inner, dialect, true, eff_w, counts)
    }
    Unary(_, inner) | Cast(inner, _) =>
      count_expr_cid_refs_weighted_ctx(inner, dialect, false, weight, counts)
    Binary(op, lhs, rhs) =>
      match op {
        And | Or => {
          let eff_w = if !in_pred && dialect_lacks_bool_expr(dialect) {
            sat_mul_pos(weight, 2)
          } else {
            weight
          }
          count_expr_cid_refs_weighted_ctx(lhs, dialect, true, eff_w, counts)
          count_expr_cid_refs_weighted_ctx(rhs, dialect, true, eff_w, counts)
        }
        Eq | Ne => {
          let is_null_cmp = is_null_literal(lhs) || is_null_literal(rhs)
          let eff_w = if !is_null_cmp &&
            !in_pred &&
            dialect_lacks_bool_expr(dialect) {
            sat_mul_pos(weight, 2)
          } else {
            weight
          }
          count_expr_cid_refs_weighted_ctx(lhs, dialect, false, eff_w, counts)
          count_expr_cid_refs_weighted_ctx(rhs, dialect, false, eff_w, counts)
        }
        Lt | Lte | Gt | Gte | In => {
          let eff_w = if !in_pred && dialect_lacks_bool_expr(dialect) {
            sat_mul_pos(weight, 2)
          } else {
            weight
          }
          count_expr_cid_refs_weighted_ctx(lhs, dialect, false, eff_w, counts)
          count_expr_cid_refs_weighted_ctx(rhs, dialect, false, eff_w, counts)
        }
        RegexSearch => {
          let base_w = if !in_pred && dialect_lacks_bool_expr(dialect) {
            sat_mul_pos(weight, 2)
          } else {
            weight
          }
          if dialect == Snowflake {
            match rhs.kind {
              Literal(String(_)) | Literal(RawString(_)) =>
                count_expr_cid_refs_weighted_ctx(
                  lhs, dialect, false, base_w, counts,
                )
              _ => {
                count_expr_cid_refs_weighted_ctx(
                  lhs,
                  dialect,
                  false,
                  sat_mul_pos(base_w, 2),
                  counts,
                )
                count_expr_cid_refs_weighted_ctx(
                  rhs,
                  dialect,
                  false,
                  sat_mul_pos(base_w, 3),
                  counts,
                )
              }
            }
          } else {
            count_expr_cid_refs_weighted_ctx(
              lhs, dialect, false, base_w, counts,
            )
            count_expr_cid_refs_weighted_ctx(
              rhs, dialect, false, base_w, counts,
            )
          }
        }
        DivInt =>
          if dialect == Ansi {
            let w3 = sat_mul_pos(weight, 3)
            count_expr_cid_refs_weighted_ctx(lhs, dialect, false, w3, counts)
            count_expr_cid_refs_weighted_ctx(rhs, dialect, false, w3, counts)
          } else {
            count_expr_cid_refs_weighted_ctx(
              lhs, dialect, false, weight, counts,
            )
            count_expr_cid_refs_weighted_ctx(
              rhs, dialect, false, weight, counts,
            )
          }
        _ => {
          count_expr_cid_refs_weighted_ctx(lhs, dialect, false, weight, counts)
          count_expr_cid_refs_weighted_ctx(rhs, dialect, false, weight, counts)
        }
      }
    BuiltinCall(name, args) => {
      let pred_builtin = match name {
        "std.in"
        | "std.regex"
        | "std.text.contains"
        | "std.text.starts_with"
        | "std.text.ends_with" => true
        _ => false
      }
      let base_w = if pred_builtin &&
        !in_pred &&
        dialect_lacks_bool_expr(dialect) {
        let is_mssql_empty_contains = name == "std.text.contains" &&
          dialect == Mssql &&
          args.length() == 2 &&
          (
            args[0].kind is Literal(String("")) ||
            args[0].kind is Literal(RawString(""))
          )
        if is_mssql_empty_contains {
          weight
        } else {
          sat_mul_pos(weight, 2)
        }
      } else {
        weight
      }
      match (name, dialect, args) {
        ("std.any" | "std.every", Mssql | Oracle, [x]) =>
          count_expr_cid_refs_weighted_ctx(
            x,
            dialect,
            true,
            sat_mul_pos(weight, 2),
            counts,
          )
        ("std.regex", Snowflake, [text, pat]) =>
          match pat.kind {
            Literal(String(_)) | Literal(RawString(_)) =>
              count_expr_cid_refs_weighted_ctx(
                text, dialect, false, base_w, counts,
              )
            _ => {
              count_expr_cid_refs_weighted_ctx(
                text,
                dialect,
                false,
                sat_mul_pos(base_w, 2),
                counts,
              )
              count_expr_cid_refs_weighted_ctx(
                pat,
                dialect,
                false,
                sat_mul_pos(base_w, 3),
                counts,
              )
            }
          }
        ("std.text.contains", Mssql, [sub, col]) =>
          match sub.kind {
            Literal(String(_)) | Literal(RawString(_)) =>
              count_expr_cid_refs_weighted_ctx(
                col, dialect, false, base_w, counts,
              )
            _ => {
              count_expr_cid_refs_weighted_ctx(
                sub,
                dialect,
                false,
                sat_mul_pos(base_w, 2),
                counts,
              )
              count_expr_cid_refs_weighted_ctx(
                col,
                dialect,
                false,
                sat_mul_pos(base_w, 2),
                counts,
              )
            }
          }
        (
          "std.text.starts_with",
          Generic
          | Ansi
          | Mysql
          | Mssql
          | Oracle
          | Redshift,
          [prefix, col],
        ) => {
          count_expr_cid_refs_weighted_ctx(
            prefix,
            dialect,
            false,
            sat_mul_pos(base_w, 2),
            counts,
          )
          count_expr_cid_refs_weighted_ctx(col, dialect, false, base_w, counts)
        }
        (
          "std.text.starts_with",
          Sqlite
          | Postgres
          | Duckdb
          | Clickhouse
          | Bigquery
          | Snowflake
          | Glaredb,
          [prefix, col],
        ) => {
          count_expr_cid_refs_weighted_ctx(
            prefix, dialect, false, base_w, counts,
          )
          count_expr_cid_refs_weighted_ctx(col, dialect, false, base_w, counts)
        }
        ("std.text.ends_with", Generic | Ansi | Oracle, [suffix, col]) => {
          count_expr_cid_refs_weighted_ctx(
            suffix,
            dialect,
            false,
            sat_mul_pos(base_w, 4),
            counts,
          )
          count_expr_cid_refs_weighted_ctx(
            col,
            dialect,
            false,
            sat_mul_pos(base_w, 3),
            counts,
          )
        }
        (
          "std.text.ends_with",
          Postgres
          | Mysql
          | Mssql
          | Redshift
          | Glaredb,
          [suffix, col],
        ) => {
          count_expr_cid_refs_weighted_ctx(
            suffix,
            dialect,
            false,
            sat_mul_pos(base_w, 2),
            counts,
          )
          count_expr_cid_refs_weighted_ctx(col, dialect, false, base_w, counts)
        }
        (
          "std.text.ends_with",
          Duckdb
          | Clickhouse
          | Bigquery
          | Snowflake,
          [suffix, col],
        ) => {
          count_expr_cid_refs_weighted_ctx(
            suffix, dialect, false, base_w, counts,
          )
          count_expr_cid_refs_weighted_ctx(col, dialect, false, base_w, counts)
        }
        ("std.text.ends_with", Sqlite, [suffix, col]) =>
          match suffix.kind {
            Literal(String(_)) | Literal(RawString(_)) =>
              count_expr_cid_refs_weighted_ctx(
                col, dialect, false, base_w, counts,
              )
            _ => {
              count_expr_cid_refs_weighted_ctx(
                suffix,
                dialect,
                false,
                sat_mul_pos(base_w, 3),
                counts,
              )
              count_expr_cid_refs_weighted_ctx(
                col,
                dialect,
                false,
                sat_mul_pos(base_w, 3),
                counts,
              )
            }
          }
        _ =>
          for a in args {
            count_expr_cid_refs_weighted_ctx(a, dialect, false, base_w, counts)
          }
      }
    }
    Case(branches, otherwise) => {
      for br in branches {
        let (cond, val) = br
        count_expr_cid_refs_weighted_ctx(cond, dialect, true, weight, counts)
        count_expr_cid_refs_weighted_ctx(val, dialect, false, weight, counts)
      }
      match otherwise {
        Some(o) =>
          count_expr_cid_refs_weighted_ctx(o, dialect, false, weight, counts)
        None => ()
      }
    }
    SString(parts) | FString(parts) =>
      for p in parts {
        match p {
          Literal(_) => ()
          Expr(e, _) =>
            count_expr_cid_refs_weighted_ctx(e, dialect, false, weight, counts)
        }
      }
    Array(items) =>
      for it in items {
        count_expr_cid_refs_weighted_ctx(it, dialect, false, weight, counts)
      }
    Range(start_opt, end_opt) => {
      match start_opt {
        Some(s) =>
          count_expr_cid_refs_weighted_ctx(s, dialect, false, weight, counts)
        None => ()
      }
      match end_opt {
        Some(e) =>
          count_expr_cid_refs_weighted_ctx(e, dialect, false, weight, counts)
        None => ()
      }
    }
  }
}

///|
/// Count weighted SQL-expansion `ColumnRef(cid)` occurrences in an `@rq.Expr` (scalar context).
fn count_expr_cid_refs(
  expr : @rq.Expr,
  dialect : Dialect,
  counts : Map[Int32, Int32],
) -> Unit {
  count_expr_cid_refs_weighted_ctx(expr, dialect, false, 1, counts)
}

///|
/// Count weighted SQL-expansion `ColumnRef(cid)` occurrences in an `@rq.Expr` rendered in predicate context.
fn count_expr_cid_refs_in_pred(
  expr : @rq.Expr,
  dialect : Dialect,
  counts : Map[Int32, Int32],
) -> Unit {
  count_expr_cid_refs_weighted_ctx(expr, dialect, true, 1, counts)
}

///|
/// Validate a discarded expression (e.g. `std.count(x)`'s argument) in `validate_only` mode:
/// executes full scope, parameter, dialect, and `remaining_nodes` checks without allocating
/// discarded SQL strings or inflating `max_output_bytes`.
fn validate_discarded_expr(
  x : @rq.Expr,
  arg_ctx : ExprRenderCtx,
) -> Result[Unit, SqlError] {
  let val_ctx : ExprRenderCtx = { ..arg_ctx, validate_only: true, }
  match render_expr(x, val_ctx) {
    Ok(_) => Ok(())
    Err(e) => Err(e)
  }
}

///|
fn is_null_literal(expr : @rq.Expr) -> Bool {
  match expr.kind {
    Literal(Null) => true
    _ => false
  }
}

///|
/// Check whether `name` is one of the PRQL SQL aggregate built-in functions.
fn is_aggregate_builtin(name : String) -> Bool {
  match name {
    "std.count"
    | "std.sum"
    | "std.average"
    | "std.min"
    | "std.max"
    | "std.any"
    | "std.every"
    | "std.stddev" => true
    _ => false
  }
}

///|
/// Check whether `expr` (expanding any inlined bindings transitively with monotonic visited set)
/// contains at least one SQL aggregate function call or raw `SString`.
/// Used to detect 0-key global aggregates whose `SELECT` list lacks any aggregate call (B4.2).
fn expr_contains_aggregate_or_sstring(
  expr : @rq.Expr,
  bindings : Map[Int32, ColBinding],
  visiting : Array[Int32],
) -> Bool {
  let visited : Map[Int32, Bool] = Map([])
  for v in visiting {
    visited.set(v, true)
  }
  expr_contains_aggregate_or_sstring_memo(expr, bindings, visited)
}

///|
fn expr_contains_aggregate_or_sstring_memo(
  expr : @rq.Expr,
  bindings : Map[Int32, ColBinding],
  visited : Map[Int32, Bool],
) -> Bool {
  match expr.kind {
    ColumnRef(cid) =>
      if visited.contains(cid) {
        false
      } else {
        match bindings.get(cid) {
          Some(Inline(inlined)) => {
            visited.set(cid, true)
            expr_contains_aggregate_or_sstring_memo(inlined, bindings, visited)
          }
          _ => false
        }
      }
    Literal(_) | Param(_) => false
    Unary(_, inner) | Cast(inner, _) =>
      expr_contains_aggregate_or_sstring_memo(inner, bindings, visited)
    Binary(_, lhs, rhs) =>
      expr_contains_aggregate_or_sstring_memo(lhs, bindings, visited) ||
      expr_contains_aggregate_or_sstring_memo(rhs, bindings, visited)
    BuiltinCall(name, args) => {
      if is_aggregate_builtin(name) {
        return true
      }
      for a in args {
        if expr_contains_aggregate_or_sstring_memo(a, bindings, visited) {
          return true
        }
      }
      false
    }
    Case(branches, otherwise) => {
      for br in branches {
        let (cond, val) = br
        if expr_contains_aggregate_or_sstring_memo(cond, bindings, visited) ||
          expr_contains_aggregate_or_sstring_memo(val, bindings, visited) {
          return true
        }
      }
      match otherwise {
        Some(o) => expr_contains_aggregate_or_sstring_memo(o, bindings, visited)
        None => false
      }
    }
    SString(_) => true
    FString(parts) => {
      for p in parts {
        match p {
          Literal(_) => ()
          Expr(e, _) =>
            if expr_contains_aggregate_or_sstring_memo(e, bindings, visited) {
              return true
            }
        }
      }
      false
    }
    Array(items) => {
      for it in items {
        if expr_contains_aggregate_or_sstring_memo(it, bindings, visited) {
          return true
        }
      }
      false
    }
    Range(start_opt, end_opt) => {
      let s_hit = match start_opt {
        Some(s) => expr_contains_aggregate_or_sstring_memo(s, bindings, visited)
        None => false
      }
      let e_hit = match end_opt {
        Some(e) => expr_contains_aggregate_or_sstring_memo(e, bindings, visited)
        None => false
      }
      s_hit || e_hit
    }
  }
}

///|
/// Check whether `expr` (expanding any inlined `stage_computes` transitively with monotonic
/// visited set) contains at least one raw `SString` expression (potentially volatile UDF).
fn expr_contains_sstring(
  expr : @rq.Expr,
  stage_computes : Map[Int32, @rq.Compute],
  visiting : Array[Int32],
) -> Bool {
  let visited : Map[Int32, Bool] = Map([])
  for v in visiting {
    visited.set(v, true)
  }
  expr_contains_sstring_memo(expr, stage_computes, visited)
}

///|
fn expr_contains_sstring_memo(
  expr : @rq.Expr,
  stage_computes : Map[Int32, @rq.Compute],
  visited : Map[Int32, Bool],
) -> Bool {
  match expr.kind {
    ColumnRef(cid) =>
      if visited.contains(cid) {
        false
      } else {
        match stage_computes.get(cid) {
          Some(comp) => {
            visited.set(cid, true)
            expr_contains_sstring_memo(comp.expr, stage_computes, visited)
          }
          None => false
        }
      }
    Literal(_) | Param(_) => false
    Unary(_, inner) | Cast(inner, _) =>
      expr_contains_sstring_memo(inner, stage_computes, visited)
    Binary(_, lhs, rhs) =>
      expr_contains_sstring_memo(lhs, stage_computes, visited) ||
      expr_contains_sstring_memo(rhs, stage_computes, visited)
    BuiltinCall(_, args) => {
      for a in args {
        if expr_contains_sstring_memo(a, stage_computes, visited) {
          return true
        }
      }
      false
    }
    Case(branches, otherwise) => {
      for br in branches {
        let (cond, val) = br
        if expr_contains_sstring_memo(cond, stage_computes, visited) ||
          expr_contains_sstring_memo(val, stage_computes, visited) {
          return true
        }
      }
      match otherwise {
        Some(o) => expr_contains_sstring_memo(o, stage_computes, visited)
        None => false
      }
    }
    SString(_) => true
    FString(parts) => {
      for p in parts {
        match p {
          Literal(_) => ()
          Expr(e, _) =>
            if expr_contains_sstring_memo(e, stage_computes, visited) {
              return true
            }
        }
      }
      false
    }
    Array(items) => {
      for it in items {
        if expr_contains_sstring_memo(it, stage_computes, visited) {
          return true
        }
      }
      false
    }
    Range(start_opt, end_opt) => {
      let s_hit = match start_opt {
        Some(s) => expr_contains_sstring_memo(s, stage_computes, visited)
        None => false
      }
      let e_hit = match end_opt {
        Some(e) => expr_contains_sstring_memo(e, stage_computes, visited)
        None => false
      }
      s_hit || e_hit
    }
  }
}

///|
/// Resolve whether `cid` expands to a static signed 64-bit integer constant
/// (following transitive `Inline` bindings with cycle protection).
fn resolve_inline_const_int64(
  cid : Int32,
  bindings : Map[Int32, ColBinding],
  visiting : Array[Int32],
) -> Int64? {
  if visiting.contains(cid) {
    return None
  }
  match bindings.get(cid) {
    Some(Inline(expr)) =>
      match eval_const_int64(expr) {
        Some(v) => Some(v)
        None =>
          match expr.kind {
            ColumnRef(next_cid) => {
              visiting.push(cid)
              let res = resolve_inline_const_int64(next_cid, bindings, visiting)
              let _ = visiting.pop()
              res
            }
            _ => None
          }
      }
    _ => None
  }
}

///|
/// Check whether rendered SQL is a bare signed integer literal (`1`, `-1`, `+2`) that SQLite
/// would misinterpret as a 1-based positional `SELECT` column ordinal in `GROUP BY`.
fn is_bare_signed_int_sql(sql : String) -> Bool {
  let trimmed = trim_ascii_ws(sql)
  if trimmed.is_empty() {
    return false
  }
  let mut idx : Int32 = 0
  let mut saw_digit = false
  for ch in trimmed {
    if idx == 0 && (ch == '+' || ch == '-') {
      idx += 1
      continue
    }
    if !is_ascii_digit(ch) {
      return false
    }
    saw_digit = true
    idx += 1
  }
  saw_digit
}

///|
/// Check whether referencing `phys_name` bare in `ORDER BY` / `GROUP BY` / `HAVING`
/// would be captured by a different `SELECT` output alias (or collide under a wildcard `SELECT`).
fn needs_order_by_qualification(
  ctx : ExprRenderCtx,
  phys_name : String,
  cid : Int32,
) -> Bool {
  match ctx.order_by_aliases {
    None => false
    Some(alias_map) => {
      let key = ascii_to_lower(phys_name)
      match alias_map.get(key) {
        None => false
        Some(cids) => {
          if ctx.order_by_has_wildcard {
            return true
          }
          for other in cids {
            if other != cid {
              return true
            }
          }
          false
        }
      }
    }
  }
}

///|
/// Return `true` when `expr` (expanding `Inline` bindings cycle-safely with DAG memoization)
/// contains no column/window/s-string reference — i.e. is a pure constant forbidden in BigQuery `PARTITION BY`.
fn binding_expr_is_pure_constant(
  expr : @rq.Expr,
  bindings : Map[Int32, ColBinding],
  visiting : Array[Int32],
) -> Bool {
  let visiting_map : Map[Int32, Bool] = Map([])
  for v in visiting {
    visiting_map.set(v, true)
  }
  binding_expr_is_pure_constant_memo(expr, bindings, visiting_map, Map([]), [
    false,
  ])
}

///|
fn binding_expr_is_pure_constant_memo(
  expr : @rq.Expr,
  bindings : Map[Int32, ColBinding],
  visiting : Map[Int32, Bool],
  memo : Map[Int32, Bool],
  hit_cycle : Array[Bool],
) -> Bool {
  match expr.kind {
    Literal(_) | Param(_) => true
    SString(_) => false
    ColumnRef(cid) => {
      match memo.get(cid) {
        Some(v) => return v
        None => ()
      }
      if visiting.contains(cid) {
        hit_cycle[0] = true
        false
      } else {
        match bindings.get(cid) {
          Some(Inline(inner)) => {
            let prev_cycle = hit_cycle[0]
            hit_cycle[0] = false
            visiting.set(cid, true)
            let res = binding_expr_is_pure_constant_memo(
              inner, bindings, visiting, memo, hit_cycle,
            )
            visiting.remove(cid)
            if !hit_cycle[0] {
              memo.set(cid, res)
            }
            hit_cycle[0] = prev_cycle || hit_cycle[0]
            res
          }
          Some(Source(_, _)) | Some(InlineWindow(_)) | None => false
        }
      }
    }
    Unary(_, inner) | Cast(inner, _) =>
      binding_expr_is_pure_constant_memo(
        inner, bindings, visiting, memo, hit_cycle,
      )
    Binary(_, l, r) =>
      binding_expr_is_pure_constant_memo(l, bindings, visiting, memo, hit_cycle) &&
      binding_expr_is_pure_constant_memo(r, bindings, visiting, memo, hit_cycle)
    BuiltinCall(_, args) | Array(args) => {
      for a in args {
        if !binding_expr_is_pure_constant_memo(
            a, bindings, visiting, memo, hit_cycle,
          ) {
          return false
        }
      }
      true
    }
    Case(branches, otherwise) => {
      for br in branches {
        let (c, v) = br
        if !binding_expr_is_pure_constant_memo(
            c, bindings, visiting, memo, hit_cycle,
          ) ||
          !binding_expr_is_pure_constant_memo(
            v, bindings, visiting, memo, hit_cycle,
          ) {
          return false
        }
      }
      match otherwise {
        Some(o) =>
          binding_expr_is_pure_constant_memo(
            o, bindings, visiting, memo, hit_cycle,
          )
        None => true
      }
    }
    FString(parts) => {
      for p in parts {
        match p {
          Literal(_) => ()
          Expr(e, _) =>
            if !binding_expr_is_pure_constant_memo(
                e, bindings, visiting, memo, hit_cycle,
              ) {
              return false
            }
        }
      }
      true
    }
    Range(s_opt, e_opt) => {
      let s_ok = match s_opt {
        Some(s) =>
          binding_expr_is_pure_constant_memo(
            s, bindings, visiting, memo, hit_cycle,
          )
        None => true
      }
      let e_ok = match e_opt {
        Some(e) =>
          binding_expr_is_pure_constant_memo(
            e, bindings, visiting, memo, hit_cycle,
          )
        None => true
      }
      s_ok && e_ok
    }
  }
}
