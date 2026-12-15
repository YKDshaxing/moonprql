///|
/// Operator precedence tiers for SQL expression rendering (higher binds tighter).
const PREC_SSTRING : Int32 = 5

///|
const PREC_OR : Int32 = 10

///|
const PREC_AND : Int32 = 20

///|
const PREC_NOT : Int32 = 30

///|
const PREC_CMP : Int32 = 40

///|
/// Low precedence assigned to emitted `||` concatenations so outer arithmetic operators
/// always parenthesize them, while children `< PREC_ATOM` are parenthesized to protect
/// against SQLite's unusually high `||` binding power.
const PREC_CONCAT : Int32 = 45

///|
const PREC_ADD : Int32 = 50

///|
const PREC_MUL : Int32 = 60

///|
const PREC_UNARY : Int32 = 80

///|
const PREC_ATOM : Int32 = 100

///|
/// Rendered SQL expression fragment carrying effective precedence and leading-sign flags
/// to prevent `--` line comments (`-(-x)`, `a - (-b)`) even through scalar inlining.
priv struct RenderedExpr {
  sql : String
  prec : Int32
  starts_with_minus : Bool
  starts_with_plus : Bool
}

///|
fn atom_expr(sql : String) -> RenderedExpr {
  { sql, prec: PREC_ATOM, starts_with_minus: false, starts_with_plus: false, }
}

///|
/// How a column ID (`cid`) resolves inside the active SQL stage.
priv enum ColBinding {
  /// Concrete column exposed by an active `FROM`/`JOIN` source: `(phys_name, pre_quoted_table_qualifier)`.
  Source(String, String)
  /// Scalar or aggregate `Compute` expression inlined into the current SQL stage.
  Inline(@rq.Expr)
  /// Atomic window `Compute` (`window: Some(_)`) inlined into the current SQL stage.
  InlineWindow(@rq.Compute)
}

///|
/// Shared budget tracking inline AST node expansion and approximate emitted bytes
/// to abort exponential expression bombs (`a = x + x; b = a + a; ...`) before OOM.
priv struct RenderBudget {
  mut remaining_nodes : Int32
  mut estimated_bytes : Int32
  max_output_bytes : Int32
}

///|
fn RenderBudget::new(limits : @rq.CompileLimits) -> RenderBudget {
  let max_out = if limits.max_output_bytes < 0 {
    0
  } else {
    limits.max_output_bytes
  }
  let base_nodes : Int32 = 32768
  let limit_nodes : Int32 = if limits.max_expansion_steps > 0 &&
    limits.max_expansion_steps <= 268435455 {
    let scaled = limits.max_expansion_steps * 8
    if scaled > base_nodes {
      scaled
    } else {
      base_nodes
    }
  } else {
    base_nodes
  }
  {
    remaining_nodes: limit_nodes,
    estimated_bytes: 0,
    max_output_bytes: max_out,
  }
}

///|
fn RenderBudget::charge_node(
  self : RenderBudget,
  span : @syntax.Span,
) -> Result[Unit, SqlError] {
  self.remaining_nodes -= 1
  if self.remaining_nodes < 0 {
    return Err(
      SqlError::new(
        OutputTooLarge,
        "expression expansion exceeded inline node budget",
        span,
        hint="simplify chained scalar derivations or close the schema with an explicit `select`",
      ),
    )
  }
  Ok(())
}

///|
fn RenderBudget::charge_bytes(
  self : RenderBudget,
  bytes : Int32,
  span : @syntax.Span,
) -> Result[Unit, SqlError] {
  // Fast OOM guard with generous headroom; exact UTF-8 byte cap is checked on final SQL.
  let fast_cap : Int32 = if self.max_output_bytes > 1_000_000_000 {
    2_000_000_000
  } else {
    self.max_output_bytes * 2 + 4096
  }
  if bytes > fast_cap || self.estimated_bytes > fast_cap - bytes {
    return Err(
      SqlError::new(
        OutputTooLarge,
        "generated SQL exceeded `max_output_bytes` limit of \{self.max_output_bytes}",
        span,
        hint="simplify the query or raise CompileLimits::max_output_bytes",
      ),
    )
  }
  self.estimated_bytes += bytes
  Ok(())
}

///|
/// Expression SQL evaluation context (`Scalar` value expression vs `Predicate` boolean search condition).
/// Required by dialects without first-class SQL boolean expressions (`Mssql`, `Oracle`).
#derive(Eq)
priv enum ExprContext {
  Scalar
  Predicate
}

///|
/// Expression rendering environment for a single SQL `SELECT` stage.
priv struct ExprRenderCtx {
  query : @rq.Query
  dialect : Dialect
  policy : SqlPolicy
  bindings : Map[Int32, ColBinding]
  /// When `true`, always qualify every `Source(phys_name, qual)` as `qual.col` (multi-table `JOIN` stages).
  qualify_source_cols : Bool
  /// When `true`, aggregate builtins (`std.count`, `std.sum`, ...) are allowed.
  /// Recursively forced to `false` inside aggregate function arguments to block nested aggregates.
  allow_aggregates : Bool
  /// When `true`, atomic window computations (`InlineWindow`) are allowed.
  /// Recursively forced to `false` in `WHERE`/`GROUP BY`/`HAVING`/`ON`, window arguments, and `OVER (...)`.
  allow_windows : Bool
  /// Present while rendering `ORDER BY`, `GROUP BY`, or `HAVING`:
  /// lowercased `SELECT` output alias -> owning `cid`s for Alias Capture protection.
  order_by_aliases : Map[String, Array[Int32]]?
  /// True while checking Alias Capture on a `SELECT` clause containing `*` / `t.*`.
  order_by_has_wildcard : Bool
  /// Active `cid` expansion stack preventing cyclic inline expansion.
  expanding_cids : Array[Int32]
  /// Statically known floating-point column IDs (propagated across CTEs, `Literal` tables, `let`s, joins, set-ops, and loops).
  known_float_cids : Map[Int32, Bool]
  /// Column IDs whose value transitively depends on an opaque raw `SString` expression
  /// (propagated across CTEs, `Literal` tables, `let`s, joins, set-ops, windows, and loops).
  sstring_source_cids : Map[Int32, Bool]
  /// Column IDs statically classified for Oracle `as bool` validation (propagated across CTEs, `Literal` tables, `let`s, set-ops, and loops).
  non_numeric_cids : Map[Int32, OracleStaticType]
  /// Current SQL `CASE ... END` nesting depth (enforces SQL Server's 10-level limit).
  case_depth : Int32
  /// Current SQL evaluation context (`Scalar` vs `Predicate`).
  context : ExprContext
  /// When `true`, perform full semantic/scope/arity/frame/dialect/node-budget validation
  /// without allocating discarded SQL strings or charging output bytes against `max_output_bytes`.
  validate_only : Bool
  budget : RenderBudget
}

///|
fn with_scalar_ctx(ctx : ExprRenderCtx) -> ExprRenderCtx {
  if ctx.context == Scalar {
    ctx
  } else {
    { ..ctx, context: Scalar, }
  }
}

///|
fn with_predicate_ctx(ctx : ExprRenderCtx) -> ExprRenderCtx {
  if ctx.context == Predicate {
    ctx
  } else {
    { ..ctx, context: Predicate, }
  }
}

///|
fn wrap_scalar_as_predicate(
  r : RenderedExpr,
  span : @syntax.Span,
  ctx : ExprRenderCtx,
) -> Result[RenderedExpr, SqlError] {
  if ctx.validate_only {
    return Ok(atom_expr("0"))
  }
  let inner_sql = if r.prec <= PREC_CMP { "(" + r.sql + ")" } else { r.sql }
  match ctx.budget.charge_bytes(7, span) {
    Ok(_) =>
      Ok({
        sql: inner_sql + " <> 0",
        prec: PREC_CMP,
        starts_with_minus: r.prec > PREC_CMP && r.starts_with_minus,
        starts_with_plus: r.prec > PREC_CMP && r.starts_with_plus,
      })
    Err(e) => Err(e)
  }
}

///|
fn wrap_pred_as_scalar(
  r : RenderedExpr,
  two_valued : Bool,
  span : @syntax.Span,
  ctx : ExprRenderCtx,
) -> Result[RenderedExpr, SqlError] {
  if ctx.validate_only {
    return Ok(atom_expr("0"))
  }
  if two_valued {
    let sql = "CASE WHEN " + r.sql + " THEN 1 ELSE 0 END"
    match ctx.budget.charge_bytes(30, span) {
      Ok(_) => Ok(atom_expr(sql))
      Err(e) => Err(e)
    }
  } else {
    let neg_body = if r.prec < PREC_ATOM { "(" + r.sql + ")" } else { r.sql }
    let sql = "CASE WHEN " +
      r.sql +
      " THEN 1 WHEN NOT " +
      neg_body +
      " THEN 0 ELSE NULL END"
    match ctx.budget.charge_bytes(46 + utf8_byte_len(r.sql), span) {
      Ok(_) => Ok(atom_expr(sql))
      Err(e) => Err(e)
    }
  }
}

///|
/// Return `true` if `expr` contains a raw `SString` directly, via an inlined compute,
/// or via a CTE/table column in `sstring_source_cids`.
fn expr_contains_opaque_sstring(
  expr : @rq.Expr,
  bindings : Map[Int32, ColBinding],
  sstring_source_cids : Map[Int32, Bool],
  visiting : Array[Int32],
) -> Bool {
  match expr.kind {
    SString(_) => true
    Literal(_) | Param(_) => false
    ColumnRef(cid) =>
      if sstring_source_cids.contains(cid) {
        true
      } else if visiting.contains(cid) {
        false
      } else {
        match bindings.get(cid) {
          Some(Inline(inner)) => {
            visiting.push(cid)
            let found = expr_contains_opaque_sstring(
              inner, bindings, sstring_source_cids, visiting,
            )
            let _ = visiting.pop()
            found
          }
          Some(InlineWindow(comp)) => {
            visiting.push(cid)
            let mut found = expr_contains_opaque_sstring(
              comp.expr,
              bindings,
              sstring_source_cids,
              visiting,
            )
            if !found {
              match comp.window {
                Some(win) => {
                  for pcid in win.partition {
                    if expr_contains_opaque_sstring(
                        { kind: ColumnRef(pcid), span: comp.span, },
                        bindings,
                        sstring_source_cids,
                        visiting,
                      ) {
                      found = true
                      break
                    }
                  }
                  if !found {
                    for cs in win.sort {
                      if expr_contains_opaque_sstring(
                          { kind: ColumnRef(cs.column), span: comp.span, },
                          bindings,
                          sstring_source_cids,
                          visiting,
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
            let _ = visiting.pop()
            found
          }
          Some(Source(_, _)) | None => false
        }
      }
    Unary(_, inner) | Cast(inner, _) =>
      expr_contains_opaque_sstring(
        inner, bindings, sstring_source_cids, visiting,
      )
    Binary(_, lhs, rhs) =>
      expr_contains_opaque_sstring(lhs, bindings, sstring_source_cids, visiting) ||
      expr_contains_opaque_sstring(rhs, bindings, sstring_source_cids, visiting)
    BuiltinCall(_, args) | Array(args) => {
      for a in args {
        if expr_contains_opaque_sstring(
            a, bindings, sstring_source_cids, visiting,
          ) {
          return true
        }
      }
      false
    }
    Case(branches, otherwise) => {
      for br in branches {
        let (c, v) = br
        if expr_contains_opaque_sstring(
            c, bindings, sstring_source_cids, visiting,
          ) ||
          expr_contains_opaque_sstring(
            v, bindings, sstring_source_cids, visiting,
          ) {
          return true
        }
      }
      match otherwise {
        Some(o) =>
          expr_contains_opaque_sstring(
            o, bindings, sstring_source_cids, visiting,
          )
        None => false
      }
    }
    FString(parts) => {
      for p in parts {
        match p {
          Literal(_) => ()
          Expr(e, _) =>
            if expr_contains_opaque_sstring(
                e, bindings, sstring_source_cids, visiting,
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
          expr_contains_opaque_sstring(
            s, bindings, sstring_source_cids, visiting,
          )
        None => false
      }
      let e_hit = match e_opt {
        Some(e) =>
          expr_contains_opaque_sstring(
            e, bindings, sstring_source_cids, visiting,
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
    ColumnRef(cid) =>
      if visiting.contains(cid) {
        false
      } else {
        match bindings.get(cid) {
          Some(Inline(inner)) => {
            visiting.push(cid)
            let res = expr_is_known_boolean(inner, bindings, visiting)
            let _ = visiting.pop()
            res
          }
          _ => false
        }
      }
    Case(branches, otherwise) => {
      if branches.is_empty() {
        return match otherwise {
          Some(o) => expr_is_known_boolean(o, bindings, visiting)
          None => false
        }
      }
      for br in branches {
        let (_, v) = br
        if !(is_null_literal(v) || expr_is_known_boolean(v, bindings, visiting)) {
          return false
        }
      }
      match otherwise {
        Some(o) =>
          is_null_literal(o) || expr_is_known_boolean(o, bindings, visiting)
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
        classify_oracle_static_type(
          inner, bindings, col_types, visiting, resolve_missing_as_unknown,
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
            classify_oracle_static_type(
              lhs, bindings, col_types, visiting, resolve_missing_as_unknown,
            ) {
            Some(v) => v
            None => return None
          }
          let rk = match
            classify_oracle_static_type(
              rhs, bindings, col_types, visiting, resolve_missing_as_unknown,
            ) {
            Some(v) => v
            None => return None
          }
          Some(join_oracle_static_type(lk, rk))
        }
        Add => {
          let lk = match
            classify_oracle_static_type(
              lhs, bindings, col_types, visiting, resolve_missing_as_unknown,
            ) {
            Some(v) => v
            None => return None
          }
          let rk = match
            classify_oracle_static_type(
              rhs, bindings, col_types, visiting, resolve_missing_as_unknown,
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
            classify_oracle_static_type(
              lhs, bindings, col_types, visiting, resolve_missing_as_unknown,
            ) {
            Some(v) => v
            None => return None
          }
          let rk = match
            classify_oracle_static_type(
              rhs, bindings, col_types, visiting, resolve_missing_as_unknown,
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
            classify_oracle_static_type(
              lhs, bindings, col_types, visiting, resolve_missing_as_unknown,
            ) {
            Some(v) => v
            None => return None
          }
          let rk = match
            classify_oracle_static_type(
              rhs, bindings, col_types, visiting, resolve_missing_as_unknown,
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
            classify_oracle_static_type(
              lhs, bindings, col_types, visiting, resolve_missing_as_unknown,
            ) {
            Some(v) => v
            None => return None
          }
          let rk = match
            classify_oracle_static_type(
              rhs, bindings, col_types, visiting, resolve_missing_as_unknown,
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
          classify_oracle_static_type(
            v, bindings, col_types, visiting, resolve_missing_as_unknown,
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
            classify_oracle_static_type(
              o, bindings, col_types, visiting, resolve_missing_as_unknown,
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
            classify_oracle_static_type(
              args[0],
              bindings,
              col_types,
              visiting,
              resolve_missing_as_unknown,
            )
          } else {
            Some(Unknown)
          }
        "std.lag" | "std.lead" =>
          if args.length() == 2 {
            classify_oracle_static_type(
              args[1],
              bindings,
              col_types,
              visiting,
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
          if visiting.contains(cid) {
            if resolve_missing_as_unknown {
              Some(Unknown)
            } else {
              None
            }
          } else {
            match bindings.get(cid) {
              Some(Inline(inner)) => {
                visiting.push(cid)
                let res = classify_oracle_static_type(
                  inner, bindings, col_types, visiting, resolve_missing_as_unknown,
                )
                let _ = visiting.pop()
                res
              }
              Some(InlineWindow(comp)) => {
                visiting.push(cid)
                let res = classify_oracle_static_type(
                  comp.expr,
                  bindings,
                  col_types,
                  visiting,
                  resolve_missing_as_unknown,
                )
                let _ = visiting.pop()
                res
              }
              _ => if resolve_missing_as_unknown { Some(Unknown) } else { None }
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
/// Enter a nested `CASE ... END` expression context, enforcing SQL Server's documented
/// maximum nesting limit of 10 `CASE` levels (both normal and `validate_only` modes).
fn enter_case_ctx(
  ctx : ExprRenderCtx,
  span : @syntax.Span,
) -> Result[ExprRenderCtx, SqlError] {
  let next = ctx.case_depth + 1
  if ctx.dialect == Mssql && next > 10 {
    return Err(
      SqlError::new(
        UnsupportedFeature,
        "SQL Server allows at most 10 nested `CASE` expressions (reached depth \{next})",
        span,
        hint="simplify nested boolean/case expressions or split intermediate expressions into separate `derive` stages",
      ),
    )
  }
  Ok({ ..ctx, case_depth: next, })
}

///|
/// Pre-flight check before unconditionally wrapping a SQL predicate into a scalar `CASE`
/// expression (used by `Mssql`/`Oracle` scalar boolean conversion and `std.any`/`std.every`).
/// Blocks 2-evaluation of opaque `SString` expressions (including across unmaterialized CTEs)
/// and enforces MSSQL's 10-level `CASE` nesting limit in both normal and `validate_only` modes.
fn enter_force_pred_as_scalar_ctx(
  src_exprs : Array[@rq.Expr],
  two_valued : Bool,
  span : @syntax.Span,
  ctx : ExprRenderCtx,
) -> Result[ExprRenderCtx, SqlError] {
  if !two_valued {
    for e in src_exprs {
      if expr_contains_opaque_sstring(
          e,
          ctx.bindings,
          ctx.sstring_source_cids,
          [],
        ) {
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "cannot convert a predicate containing an opaque s-string into a 3-valued scalar boolean in `\{ctx.dialect.as_str()}` without evaluating it twice",
            span,
            hint="use the s-string predicate inside `filter`, compare against `null`, or return `0`/`1`/`NULL` directly from `s\"...\"`",
          ),
        )
      }
    }
  }
  enter_case_ctx(ctx, span)
}

///|
/// Pre-flight check when a predicate expression may be wrapped into a scalar `CASE`
/// because `ctx.context == Scalar` on a dialect without first-class boolean expressions.
fn enter_pred_as_scalar_ctx(
  src_exprs : Array[@rq.Expr],
  two_valued : Bool,
  span : @syntax.Span,
  ctx : ExprRenderCtx,
) -> Result[ExprRenderCtx, SqlError] {
  if ctx.context == Scalar && dialect_lacks_bool_expr(ctx.dialect) {
    enter_force_pred_as_scalar_ctx(src_exprs, two_valued, span, ctx)
  } else {
    Ok(ctx)
  }
}

///|
fn finish_predicate_expr(
  r : RenderedExpr,
  two_valued : Bool,
  span : @syntax.Span,
  ctx : ExprRenderCtx,
) -> Result[RenderedExpr, SqlError] {
  if ctx.context == Scalar && dialect_lacks_bool_expr(ctx.dialect) {
    wrap_pred_as_scalar(r, two_valued, span, ctx)
  } else {
    Ok(r)
  }
}

///|
fn finish_scalar_expr(
  r : RenderedExpr,
  span : @syntax.Span,
  ctx : ExprRenderCtx,
) -> Result[RenderedExpr, SqlError] {
  if ctx.context == Predicate && dialect_lacks_bool_expr(ctx.dialect) {
    wrap_scalar_as_predicate(r, span, ctx)
  } else {
    Ok(r)
  }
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
/// Parse an unsigned 64-bit integer literal supporting `_` separators and `0x`/`0b`/`0o` prefixes.
fn parse_uint64_literal(raw : String) -> Int64? {
  let chars : Array[Char] = []
  for ch in raw {
    if ch != '_' {
      chars.push(ch)
    }
  }
  if chars.is_empty() {
    return None
  }
  let mut base : Int64 = 10
  let mut start : Int32 = 0
  if chars.length() >= 2 && chars[0] == '0' {
    match chars[1] {
      'x' | 'X' => {
        base = 16
        start = 2
      }
      'b' | 'B' => {
        base = 2
        start = 2
      }
      'o' | 'O' => {
        base = 8
        start = 2
      }
      _ => ()
    }
  }
  if start >= chars.length() {
    return None
  }
  let mut acc : Int64 = 0
  for i in start..<chars.length() {
    let ch = chars[i]
    let digit : Int64 = if ch >= '0' && ch <= '9' {
      (ch.to_int() - '0'.to_int()).to_int64()
    } else if ch >= 'a' && ch <= 'f' {
      (ch.to_int() - 'a'.to_int() + 10).to_int64()
    } else if ch >= 'A' && ch <= 'F' {
      (ch.to_int() - 'A'.to_int() + 10).to_int64()
    } else {
      return None
    }
    if digit >= base {
      return None
    }
    if acc > (9223372036854775807L - digit) / base {
      return None
    }
    acc = acc * base + digit
  }
  Some(acc)
}

///|
/// Evaluate an RQ expression as a static signed 64-bit integer (`_`, `0x`/`0b`/`0o`, unary `+`/`-`).
fn eval_const_int64(expr : @rq.Expr) -> Int64? {
  match expr.kind {
    Literal(Int(raw)) => parse_uint64_literal(raw)
    Unary(Pos, inner) => eval_const_int64(inner)
    Unary(Neg, inner) =>
      match inner.kind {
        Literal(Int(raw)) => {
          let sb = StringBuilder()
          for ch in raw {
            if ch != '_' {
              sb.write_char(ch)
            }
          }
          if sb.to_string() == "9223372036854775808" {
            return Some(-9223372036854775808L)
          }
          match parse_uint64_literal(raw) {
            Some(v) => Some(-v)
            None => None
          }
        }
        _ =>
          match eval_const_int64(inner) {
            Some(v) => if v == -9223372036854775808L { None } else { Some(-v) }
            None => None
          }
      }
    _ => None
  }
}

///|
/// Normalize a PRQL integer literal (`1_000`, `0xFF`, `0b1010`, `0o77`) into canonical decimal SQL.
fn normalize_int_literal(
  raw : String,
  span : @syntax.Span,
) -> Result[String, SqlError] {
  let clean_chars : Array[Char] = []
  for ch in raw {
    if ch != '_' {
      clean_chars.push(ch)
    }
  }
  if clean_chars.is_empty() {
    return Err(SqlError::new(InvalidIr, "empty integer literal", span))
  }
  let sb = StringBuilder()
  for ch in clean_chars {
    sb.write_char(ch)
  }
  let clean = sb.to_string()
  if clean_chars.length() >= 2 &&
    clean_chars[0] == '0' &&
    (
      clean_chars[1] == 'x' ||
      clean_chars[1] == 'X' ||
      clean_chars[1] == 'b' ||
      clean_chars[1] == 'B' ||
      clean_chars[1] == 'o' ||
      clean_chars[1] == 'O'
    ) {
    match parse_uint64_literal(clean) {
      Some(v) => return Ok(v.to_string())
      None =>
        return Err(
          SqlError::new(
            InvalidIr,
            "invalid or out-of-range integer literal `\{raw}`",
            span,
          ),
        )
    }
  }
  for ch in clean {
    if !is_ascii_digit(ch) {
      return Err(
        SqlError::new(InvalidIr, "invalid integer literal `\{raw}`", span),
      )
    }
  }
  Ok(clean)
}

///|
/// Normalize a PRQL floating-point literal (stripping `_` separators and validating syntax).
fn normalize_float_literal(
  raw : String,
  span : @syntax.Span,
) -> Result[String, SqlError] {
  let chars : Array[Char] = []
  for ch in raw {
    if ch != '_' {
      chars.push(ch)
    }
  }
  if chars.is_empty() {
    return Err(SqlError::new(InvalidIr, "empty float literal", span))
  }
  let n = chars.length()
  let mut i : Int32 = 0
  let mut saw_digit = false
  while i < n && is_ascii_digit(chars[i]) {
    saw_digit = true
    i += 1
  }
  if i < n && chars[i] == '.' {
    i += 1
    while i < n && is_ascii_digit(chars[i]) {
      saw_digit = true
      i += 1
    }
  }
  if !saw_digit {
    return Err(SqlError::new(InvalidIr, "invalid float literal `\{raw}`", span))
  }
  if i < n && (chars[i] == 'e' || chars[i] == 'E') {
    i += 1
    if i < n && (chars[i] == '+' || chars[i] == '-') {
      i += 1
    }
    let mut saw_exp_digit = false
    while i < n && is_ascii_digit(chars[i]) {
      saw_exp_digit = true
      i += 1
    }
    if !saw_exp_digit {
      return Err(
        SqlError::new(InvalidIr, "invalid float literal `\{raw}`", span),
      )
    }
  }
  if i != n {
    return Err(SqlError::new(InvalidIr, "invalid float literal `\{raw}`", span))
  }
  let sb = StringBuilder()
  for ch in chars {
    sb.write_char(ch)
  }
  Ok(sb.to_string())
}

///|
/// Map a whitelisted PRQL interval unit into a canonical SQL `INTERVAL` unit keyword.
fn map_interval_unit(
  unit : String,
  span : @syntax.Span,
) -> Result[String, SqlError] {
  match ascii_to_lower(unit) {
    "microsecond" | "microseconds" => Ok("MICROSECOND")
    "millisecond" | "milliseconds" => Ok("MILLISECOND")
    "second" | "seconds" => Ok("SECOND")
    "minute" | "minutes" => Ok("MINUTE")
    "hour" | "hours" => Ok("HOUR")
    "day" | "days" => Ok("DAY")
    "week" | "weeks" => Ok("WEEK")
    "month" | "months" => Ok("MONTH")
    "quarter" | "quarters" => Ok("QUARTER")
    "year" | "years" => Ok("YEAR")
    _ =>
      Err(
        SqlError::new(
          UnsupportedExpression,
          "unsupported interval unit `\{unit}`",
          span,
        ),
      )
  }
}

///|
/// Render an Oracle 19c/21c `INTERVAL` literal with required leading field precision:
/// - 1..2 significant digits: default precision `INTERVAL 'N' UNIT`
/// - 3..9 significant digits: explicit precision `INTERVAL 'N' UNIT(p)`
/// - >9 digits: rejected (`UnsupportedExpression`, Oracle max leading precision is 9).
fn format_oracle_interval(
  val_str : String,
  sql_unit : String,
  orig_val : String,
  orig_unit : String,
  span : @syntax.Span,
) -> Result[String, SqlError] {
  let chars : Array[Char] = []
  for ch in val_str {
    chars.push(ch)
  }
  let mut start : Int32 = 0
  while start + 1 < chars.length() && chars[start] == '0' {
    start += 1
  }
  let digits = chars.length() - start
  if digits <= 2 {
    Ok("INTERVAL '" + val_str + "' " + sql_unit)
  } else if digits <= 9 {
    Ok(
      "INTERVAL '" + val_str + "' " + sql_unit + "(" + digits.to_string() + ")",
    )
  } else {
    Err(
      SqlError::new(
        UnsupportedExpression,
        "interval literal `\{orig_val}\{orig_unit}` exceeds Oracle's maximum leading field precision of 9 digits",
        span,
        hint="use a smaller interval value or a larger unit",
      ),
    )
  }
}

///|
/// Validate and render a PRQL `ValueAndUnit` interval literal for `dialect`.
/// Shared by both `validate_only` and normal expression rendering so validation never diverges.
fn render_interval_literal(
  val : String,
  unit : String,
  dialect : Dialect,
  span : @syntax.Span,
) -> Result[String, SqlError] {
  match dialect {
    Sqlite =>
      return Err(
        SqlError::new(
          UnsupportedFeature,
          "interval literal `\{val}\{unit}` is not supported in `sql.sqlite`",
          span,
          hint="use `sql.generic` or SQLite date modifier expressions",
        ),
      )
    Mssql =>
      return Err(
        SqlError::new(
          UnsupportedFeature,
          "standalone interval literal `\{val}\{unit}` is not supported in `sql.mssql` (SQL Server uses `DATEADD` in date `+`/`-` arithmetic)",
          span,
          hint="combine the interval with a date/timestamp expression using `+` or `-` (e.g. `dt + 3days`)",
        ),
      )
    _ => ()
  }
  let sql_unit = match map_interval_unit(unit, span) {
    Ok(u) => u
    Err(e) => return Err(e)
  }
  let (norm_val, is_float, int_val_opt) = match
    normalize_int_literal(val, span) {
    Ok(v) => (v, false, parse_uint64_literal(val))
    Err(_) =>
      match normalize_float_literal(val, span) {
        Ok(v) => (v, true, None)
        Err(e) => return Err(e)
      }
  }
  match dialect {
    Mysql | Clickhouse | Bigquery | Ansi | Snowflake | Redshift | Oracle if is_float =>
      return Err(
        SqlError::new(
          UnsupportedExpression,
          "fractional interval literal `\{val}\{unit}` is not supported in `\{dialect.as_str()}`",
          span,
          hint="use an integer interval value or a smaller unit",
        ),
      )
    _ => ()
  }
  match dialect {
    Postgres | Glaredb =>
      if sql_unit == "QUARTER" {
        if is_float {
          Err(
            SqlError::new(
              UnsupportedExpression,
              "fractional `quarter` interval literal `\{val}\{unit}` is not supported in `\{dialect.as_str()}`",
              span,
              hint="express fractional quarters in months or days",
            ),
          )
        } else {
          match int_val_opt {
            Some(n) if n <= 9223372036854775807L / 3L =>
              Ok("INTERVAL '" + (n * 3L).to_string() + " MONTH'")
            _ =>
              Err(
                SqlError::new(
                  UnsupportedExpression,
                  "interval literal `\{val}\{unit}` overflows 64-bit integer when converted to months for `\{dialect.as_str()}`",
                  span,
                ),
              )
          }
        }
      } else {
        Ok("INTERVAL '" + norm_val + " " + sql_unit + "'")
      }
    Snowflake => Ok("INTERVAL '" + norm_val + " " + sql_unit + "'")
    Oracle =>
      if sql_unit == "QUARTER" {
        match int_val_opt {
          Some(n) if n <= 9223372036854775807L / 3L =>
            format_oracle_interval(
              (n * 3L).to_string(),
              "MONTH",
              val,
              unit,
              span,
            )
          _ =>
            Err(
              SqlError::new(
                UnsupportedExpression,
                "interval literal `\{val}\{unit}` overflows 64-bit integer when converted to months for `sql.oracle`",
                span,
              ),
            )
        }
      } else if sql_unit == "WEEK" {
        match int_val_opt {
          Some(n) if n <= 9223372036854775807L / 7L =>
            format_oracle_interval((n * 7L).to_string(), "DAY", val, unit, span)
          _ =>
            Err(
              SqlError::new(
                UnsupportedExpression,
                "interval literal `\{val}\{unit}` overflows 64-bit integer when converted to days for `sql.oracle`",
                span,
              ),
            )
        }
      } else if sql_unit == "MILLISECOND" || sql_unit == "MICROSECOND" {
        Err(
          SqlError::new(
            UnsupportedFeature,
            "interval unit `\{unit}` is not supported in `sql.oracle`",
            span,
            hint="use `year`, `quarter`, `month`, `week`, `day`, `hour`, `minute`, or `second`",
          ),
        )
      } else {
        format_oracle_interval(norm_val, sql_unit, val, unit, span)
      }
    Ansi | Redshift =>
      if sql_unit == "QUARTER" {
        match int_val_opt {
          Some(n) if n <= 9223372036854775807L / 3L =>
            Ok("INTERVAL '" + (n * 3L).to_string() + "' MONTH")
          _ =>
            Err(
              SqlError::new(
                UnsupportedExpression,
                "interval literal `\{val}\{unit}` overflows 64-bit integer when converted to months for `\{dialect.as_str()}`",
                span,
              ),
            )
        }
      } else if sql_unit == "WEEK" {
        match int_val_opt {
          Some(n) if n <= 9223372036854775807L / 7L =>
            Ok("INTERVAL '" + (n * 7L).to_string() + "' DAY")
          _ =>
            Err(
              SqlError::new(
                UnsupportedExpression,
                "interval literal `\{val}\{unit}` overflows 64-bit integer when converted to days for `\{dialect.as_str()}`",
                span,
              ),
            )
        }
      } else if dialect == Ansi &&
        (sql_unit == "MILLISECOND" || sql_unit == "MICROSECOND") {
        Err(
          SqlError::new(
            UnsupportedFeature,
            "interval unit `\{unit}` is not supported in `\{dialect.as_str()}`",
            span,
            hint="use `year`, `month`, `week`, `day`, `hour`, `minute`, or `second`",
          ),
        )
      } else {
        Ok("INTERVAL '" + norm_val + "' " + sql_unit)
      }
    Mysql =>
      if sql_unit == "MILLISECOND" {
        match int_val_opt {
          Some(n) if n <= 9223372036854775807L / 1000L =>
            Ok("INTERVAL " + (n * 1000L).to_string() + " MICROSECOND")
          _ =>
            Err(
              SqlError::new(
                UnsupportedExpression,
                "interval literal `\{val}\{unit}` overflows 64-bit integer when converted to microseconds for `sql.mysql`",
                span,
              ),
            )
        }
      } else {
        Ok("INTERVAL " + norm_val + " " + sql_unit)
      }
    Generic | Duckdb | Clickhouse | Bigquery =>
      Ok("INTERVAL " + norm_val + " " + sql_unit)
    Sqlite | Mssql =>
      Err(
        SqlError::new(
          UnsupportedFeature,
          "interval literal `\{val}\{unit}` is not supported in `\{dialect.as_str()}`",
          span,
        ),
      )
  }
}

///|
/// Validate and render a SQL Server `DATEADD(unit, ±n, dt)` call from a PRQL interval literal.
fn render_mssql_dateadd(
  dt_sql : String,
  val : String,
  unit : String,
  negate : Bool,
  iv_span : @syntax.Span,
  span : @syntax.Span,
  ctx : ExprRenderCtx,
) -> Result[RenderedExpr, SqlError] {
  let sql_unit = match map_interval_unit(unit, iv_span) {
    Ok(u) => u
    Err(e) => return Err(e)
  }
  let n_opt = match normalize_int_literal(val, iv_span) {
    Ok(_) => parse_uint64_literal(val)
    Err(_) =>
      return Err(
        SqlError::new(
          UnsupportedExpression,
          "fractional interval literal `\{val}\{unit}` is not supported in `sql.mssql` `DATEADD`",
          iv_span,
          hint="use an integer interval value or a smaller unit",
        ),
      )
  }
  let signed_str : String = match n_opt {
    Some(n) if !negate && n <= 2147483647L => n.to_string()
    Some(n) if negate && n <= 2147483648L =>
      if n == 0L {
        "0"
      } else {
        "-" + n.to_string()
      }
    _ =>
      return Err(
        SqlError::new(
          UnsupportedExpression,
          "interval literal `\{val}\{unit}` overflows SQL Server 32-bit `DATEADD` integer offset",
          iv_span,
        ),
      )
  }
  if ctx.validate_only {
    return Ok(atom_expr("0"))
  }
  let sql = "DATEADD(" + sql_unit + ", " + signed_str + ", " + dt_sql + ")"
  match
    ctx.budget.charge_bytes(
      utf8_byte_len(sql_unit) + utf8_byte_len(signed_str) + 14,
      span,
    ) {
    Ok(_) => finish_scalar_expr(atom_expr(sql), span, ctx)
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
/// Check whether `expr` (expanding any inlined bindings transitively with cycle detection)
/// contains at least one SQL aggregate function call or raw `SString`.
/// Used to detect 0-key global aggregates whose `SELECT` list lacks any aggregate call (B4.2).
fn expr_contains_aggregate_or_sstring(
  expr : @rq.Expr,
  bindings : Map[Int32, ColBinding],
  visiting : Array[Int32],
) -> Bool {
  match expr.kind {
    ColumnRef(cid) =>
      if visiting.contains(cid) {
        false
      } else {
        match bindings.get(cid) {
          Some(Inline(inlined)) => {
            visiting.push(cid)
            let found = expr_contains_aggregate_or_sstring(
              inlined, bindings, visiting,
            )
            let _ = visiting.pop()
            found
          }
          _ => false
        }
      }
    Literal(_) | Param(_) => false
    Unary(_, inner) | Cast(inner, _) =>
      expr_contains_aggregate_or_sstring(inner, bindings, visiting)
    Binary(_, lhs, rhs) =>
      expr_contains_aggregate_or_sstring(lhs, bindings, visiting) ||
      expr_contains_aggregate_or_sstring(rhs, bindings, visiting)
    BuiltinCall(name, args) => {
      if is_aggregate_builtin(name) {
        return true
      }
      for a in args {
        if expr_contains_aggregate_or_sstring(a, bindings, visiting) {
          return true
        }
      }
      false
    }
    Case(branches, otherwise) => {
      for br in branches {
        let (cond, val) = br
        if expr_contains_aggregate_or_sstring(cond, bindings, visiting) ||
          expr_contains_aggregate_or_sstring(val, bindings, visiting) {
          return true
        }
      }
      match otherwise {
        Some(o) => expr_contains_aggregate_or_sstring(o, bindings, visiting)
        None => false
      }
    }
    SString(_) => true
    FString(parts) => {
      for p in parts {
        match p {
          Literal(_) => ()
          Expr(e, _) =>
            if expr_contains_aggregate_or_sstring(e, bindings, visiting) {
              return true
            }
        }
      }
      false
    }
    Array(items) => {
      for it in items {
        if expr_contains_aggregate_or_sstring(it, bindings, visiting) {
          return true
        }
      }
      false
    }
    Range(start_opt, end_opt) => {
      let s_hit = match start_opt {
        Some(s) => expr_contains_aggregate_or_sstring(s, bindings, visiting)
        None => false
      }
      let e_hit = match end_opt {
        Some(e) => expr_contains_aggregate_or_sstring(e, bindings, visiting)
        None => false
      }
      s_hit || e_hit
    }
  }
}

///|
/// Check whether `expr` (expanding any inlined `stage_computes` transitively with cycle
/// detection) contains at least one raw `SString` expression (potentially volatile UDF).
fn expr_contains_sstring(
  expr : @rq.Expr,
  stage_computes : Map[Int32, @rq.Compute],
  visiting : Array[Int32],
) -> Bool {
  match expr.kind {
    ColumnRef(cid) =>
      if visiting.contains(cid) {
        false
      } else {
        match stage_computes.get(cid) {
          Some(comp) => {
            visiting.push(cid)
            let found = expr_contains_sstring(
              comp.expr,
              stage_computes,
              visiting,
            )
            let _ = visiting.pop()
            found
          }
          None => false
        }
      }
    Literal(_) | Param(_) => false
    Unary(_, inner) | Cast(inner, _) =>
      expr_contains_sstring(inner, stage_computes, visiting)
    Binary(_, lhs, rhs) =>
      expr_contains_sstring(lhs, stage_computes, visiting) ||
      expr_contains_sstring(rhs, stage_computes, visiting)
    BuiltinCall(_, args) => {
      for a in args {
        if expr_contains_sstring(a, stage_computes, visiting) {
          return true
        }
      }
      false
    }
    Case(branches, otherwise) => {
      for br in branches {
        let (cond, val) = br
        if expr_contains_sstring(cond, stage_computes, visiting) ||
          expr_contains_sstring(val, stage_computes, visiting) {
          return true
        }
      }
      match otherwise {
        Some(o) => expr_contains_sstring(o, stage_computes, visiting)
        None => false
      }
    }
    SString(_) => true
    FString(parts) => {
      for p in parts {
        match p {
          Literal(_) => ()
          Expr(e, _) =>
            if expr_contains_sstring(e, stage_computes, visiting) {
              return true
            }
        }
      }
      false
    }
    Array(items) => {
      for it in items {
        if expr_contains_sstring(it, stage_computes, visiting) {
          return true
        }
      }
      false
    }
    Range(start_opt, end_opt) => {
      let s_hit = match start_opt {
        Some(s) => expr_contains_sstring(s, stage_computes, visiting)
        None => false
      }
      let e_hit = match end_opt {
        Some(e) => expr_contains_sstring(e, stage_computes, visiting)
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
/// Render an `@rq.Expr` into SQL with full operator-precedence, dialect, and safety handling.
fn render_expr(
  expr : @rq.Expr,
  ctx : ExprRenderCtx,
) -> Result[RenderedExpr, SqlError] {
  match ctx.budget.charge_node(expr.span) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  match expr.kind {
    ColumnRef(cid) => render_column_ref(cid, expr.span, ctx)
    Literal(lit) => render_literal(lit, expr.span, ctx)
    Param(name) =>
      match validate_param_name(name, ctx.dialect, expr.span) {
        Ok(p) =>
          if ctx.validate_only {
            Ok(atom_expr("0"))
          } else {
            match ctx.budget.charge_bytes(utf8_byte_len(p), expr.span) {
              Ok(_) => finish_scalar_expr(atom_expr(p), expr.span, ctx)
              Err(e) => Err(e)
            }
          }
        Err(e) => Err(e)
      }
    Unary(op, inner) => render_unary(op, inner, expr.span, ctx)
    Binary(op, lhs, rhs) => render_binary(op, lhs, rhs, expr.span, ctx)
    BuiltinCall(name, args) => render_builtin_call(name, args, expr.span, ctx)
    Cast(inner, ty) => {
      let lower_ty = ascii_to_lower(ty)
      if ctx.dialect == Oracle && (lower_ty == "bool" || lower_ty == "boolean") {
        if expr_is_statically_non_numeric_for_oracle_bool(
            inner,
            ctx.bindings,
            ctx.non_numeric_cids,
            [],
          ) {
          return Err(
            SqlError::new(
              UnsupportedFeature,
              "Oracle `as bool` cannot safely convert non-numeric expression",
              expr.span,
              hint="use an explicit comparison (e.g. `col == \"true\"`) instead of `as bool`",
            ),
          )
        }
        if is_null_literal(inner) {
          if ctx.validate_only {
            return Ok(atom_expr("0"))
          }
          let sql = "CAST(NULL AS NUMBER(1))"
          return match ctx.budget.charge_bytes(23, expr.span) {
            Ok(_) => finish_scalar_expr(atom_expr(sql), expr.span, ctx)
            Err(e) => Err(e)
          }
        }
        if expr_is_known_boolean(inner, ctx.bindings, []) {
          return render_expr(inner, ctx)
        }
        let inner_r = match render_expr(inner, with_scalar_ctx(ctx)) {
          Ok(r) => r
          Err(e) => return Err(e)
        }
        if ctx.validate_only {
          return Ok(atom_expr("0"))
        }
        // Single-evaluation 3-valued boolean normalization on Oracle:
        // 0 -> 0, any non-zero (1, 2, -1, 12, ...) -> 1, NULL -> NULL (avoids ORA-01438 on NUMBER(1)).
        let sql = "ABS(SIGN(" + inner_r.sql + "))"
        return match ctx.budget.charge_bytes(11, expr.span) {
          Ok(_) => finish_scalar_expr(atom_expr(sql), expr.span, ctx)
          Err(e) => Err(e)
        }
      }
      let sql_ty = match map_cast_type(ty, ctx.dialect, expr.span) {
        Ok(t) => t
        Err(e) => return Err(e)
      }
      let inner_r = match render_expr(inner, with_scalar_ctx(ctx)) {
        Ok(r) => r
        Err(e) => return Err(e)
      }
      if ctx.validate_only {
        return Ok(atom_expr("0"))
      }
      let sql = "CAST(" + inner_r.sql + " AS " + sql_ty + ")"
      match ctx.budget.charge_bytes(10 + utf8_byte_len(sql_ty), expr.span) {
        Ok(_) => finish_scalar_expr(atom_expr(sql), expr.span, ctx)
        Err(e) => Err(e)
      }
    }
    Case(branches, otherwise) =>
      render_case(branches, otherwise, expr.span, ctx)
    SString(parts) => render_sstring_expr(parts, expr.span, ctx)
    FString(parts) => render_fstring_expr(parts, expr.span, ctx)
    Array(_) =>
      Err(
        SqlError::new(
          UnsupportedExpression,
          "standalone array expression is not supported in SQL",
          expr.span,
        ),
      )
    Range(_, _) =>
      Err(
        SqlError::new(
          UnsupportedExpression,
          "standalone range expression is not supported in SQL",
          expr.span,
        ),
      )
  }
}

///|
fn render_column_ref(
  cid : Int32,
  span : @syntax.Span,
  ctx : ExprRenderCtx,
) -> Result[RenderedExpr, SqlError] {
  match ctx.bindings.get(cid) {
    Some(Source(phys_name, table_qual)) => {
      let q_col = match quote_ident(phys_name, ctx.dialect, span) {
        Ok(q) => q
        Err(e) => return Err(e)
      }
      if ctx.validate_only {
        return Ok(atom_expr("0"))
      }
      let final_ref = if (
          ctx.qualify_source_cols ||
          needs_order_by_qualification(ctx, phys_name, cid)
        ) &&
        !table_qual.is_empty() {
        table_qual + "." + q_col
      } else {
        q_col
      }
      match ctx.budget.charge_bytes(utf8_byte_len(final_ref), span) {
        Ok(_) => finish_scalar_expr(atom_expr(final_ref), span, ctx)
        Err(e) => Err(e)
      }
    }
    Some(Inline(inlined_expr)) => {
      if ctx.expanding_cids.contains(cid) {
        return Err(
          SqlError::new(
            InvalidIr,
            "cyclic column compute reference detected for cid \{cid}",
            span,
          ),
        )
      }
      ctx.expanding_cids.push(cid)
      let res = render_expr(inlined_expr, ctx)
      let _ = ctx.expanding_cids.pop()
      res
    }
    Some(InlineWindow(comp)) => {
      if !ctx.allow_windows {
        return Err(
          SqlError::new(
            InvalidIr,
            "window computation cid \{cid} is not allowed in this SQL expression context (or nested inside another window)",
            span,
          ),
        )
      }
      if ctx.expanding_cids.contains(cid) {
        return Err(
          SqlError::new(
            InvalidIr,
            "cyclic column compute reference detected for cid \{cid}",
            span,
          ),
        )
      }
      ctx.expanding_cids.push(cid)
      let res = match render_window_compute(comp, with_scalar_ctx(ctx)) {
        Ok(r) => finish_scalar_expr(r, span, ctx)
        Err(e) => Err(e)
      }
      let _ = ctx.expanding_cids.pop()
      res
    }
    None =>
      // Fallback: check if this is a valid TableColumn from the current query (if missing, InvalidIr)
      match ctx.query.column_meta(cid) {
        None =>
          Err(
            SqlError::new(
              InvalidIr,
              "column reference cid \{cid} does not exist in Query.columns",
              span,
            ),
          )
        Some(meta) => {
          let col_label = meta.name.unwrap_or("<unnamed>")
          Err(
            SqlError::new(
              InvalidIr,
              "column reference cid \{cid} (`\{col_label}`) is not in scope in the current SQL stage",
              span,
            ),
          )
        }
      }
  }
}

///|
/// Unified dialect-aware literal validation shared by both `validate_only` and
/// normal rendering so pruned/validation-only paths never bypass temporal,
/// NUL-byte, numeric, or interval dialect checks without charging output bytes.
fn validate_literal_for_dialect(
  lit : @syntax.Literal,
  dialect : Dialect,
  span : @syntax.Span,
) -> Result[Unit, SqlError] {
  match lit {
    Null | Bool(_) => Ok(())
    Int(raw) =>
      match normalize_int_literal(raw, span) {
        Ok(_) => Ok(())
        Err(e) => Err(e)
      }
    Float(raw) =>
      match normalize_float_literal(raw, span) {
        Ok(_) => Ok(())
        Err(e) => Err(e)
      }
    String(s) | RawString(s) =>
      if dialect != Sqlite && contains_nul(s) {
        Err(
          SqlError::new(
            UnsupportedExpression,
            "string literal containing NUL byte (\\u0000) is not supported in `\{dialect.as_str()}`",
            span,
            hint="use `sql.sqlite` or remove NUL bytes from string literals",
          ),
        )
      } else {
        Ok(())
      }
    Date(s) => {
      if contains_nul(s) {
        return Err(
          SqlError::new(
            UnsupportedExpression,
            "date literal cannot contain NUL byte",
            span,
          ),
        )
      }
      if dialect == Oracle {
        validate_oracle_date_literal(s, span)
      } else {
        Ok(())
      }
    }
    Time(s) => {
      if contains_nul(s) {
        return Err(
          SqlError::new(
            UnsupportedExpression,
            "time literal cannot contain NUL byte",
            span,
          ),
        )
      }
      match dialect {
        Oracle =>
          Err(
            SqlError::new(
              UnsupportedFeature,
              "time literal is not supported in `sql.oracle` (Oracle 19c/21c has no standalone SQL TIME type)",
              span,
              hint="use a timestamp literal or string representation instead",
            ),
          )
        Sqlite =>
          match validate_sqlite_temporal(s, false, span) {
            Ok(_) => Ok(())
            Err(e) => Err(e)
          }
        _ => Ok(())
      }
    }
    Timestamp(s) => {
      if contains_nul(s) {
        return Err(
          SqlError::new(
            UnsupportedExpression,
            "timestamp literal cannot contain NUL byte",
            span,
          ),
        )
      }
      match dialect {
        Sqlite =>
          match validate_sqlite_temporal(s, true, span) {
            Ok(_) => Ok(())
            Err(e) => Err(e)
          }
        Oracle =>
          match normalize_oracle_timestamp(s, span) {
            Ok(_) => Ok(())
            Err(e) => Err(e)
          }
        _ => Ok(())
      }
    }
    ValueAndUnit(val, unit) =>
      match dialect {
        Mysql | Mssql =>
          Err(
            SqlError::new(
              UnsupportedFeature,
              "standalone interval literal `\{val}\{unit}` is not supported in `\{dialect.as_str()}` (intervals are only valid in date `+`/`-` arithmetic)",
              span,
              hint="combine the interval with a date/timestamp expression using `+` or `-` (e.g. `dt + 3days`)",
            ),
          )
        _ =>
          match render_interval_literal(val, unit, dialect, span) {
            Ok(_) => Ok(())
            Err(e) => Err(e)
          }
      }
  }
}

///|
fn render_literal(
  lit : @syntax.Literal,
  span : @syntax.Span,
  ctx : ExprRenderCtx,
) -> Result[RenderedExpr, SqlError] {
  match validate_literal_for_dialect(lit, ctx.dialect, span) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  if ctx.validate_only {
    return Ok(atom_expr("0"))
  }
  let rendered : RenderedExpr = match lit {
    Null => atom_expr("NULL")
    Bool(true) =>
      if dialect_lacks_bool_expr(ctx.dialect) {
        if ctx.context == Predicate {
          {
            sql: "1 = 1",
            prec: PREC_CMP,
            starts_with_minus: false,
            starts_with_plus: false,
          }
        } else {
          atom_expr("1")
        }
      } else {
        atom_expr("TRUE")
      }
    Bool(false) =>
      if dialect_lacks_bool_expr(ctx.dialect) {
        if ctx.context == Predicate {
          {
            sql: "1 = 0",
            prec: PREC_CMP,
            starts_with_minus: false,
            starts_with_plus: false,
          }
        } else {
          atom_expr("0")
        }
      } else {
        atom_expr("FALSE")
      }
    Int(raw) =>
      match normalize_int_literal(raw, span) {
        Ok(s) => atom_expr(s)
        Err(e) => return Err(e)
      }
    Float(raw) =>
      match normalize_float_literal(raw, span) {
        Ok(s) => atom_expr(s)
        Err(e) => return Err(e)
      }
    String(s) | RawString(s) =>
      match quote_string_literal(s, ctx.dialect, span) {
        Ok((sql, is_concat)) =>
          if is_concat {
            {
              sql,
              prec: PREC_CONCAT,
              starts_with_minus: false,
              starts_with_plus: false,
            }
          } else {
            atom_expr(sql)
          }
        Err(e) => return Err(e)
      }
    Date(s) => {
      let q = quote_simple_sql_string_for_dialect(s, ctx.dialect)
      match ctx.dialect {
        Sqlite => atom_expr("DATE(" + q + ")")
        Clickhouse => atom_expr("toDate(" + q + ")")
        Mssql => atom_expr("CAST(" + q + " AS DATE)")
        Mysql if has_backslash_or_ctrl(s) =>
          atom_expr("CAST(" + q + " AS DATE)")
        Generic
        | Postgres
        | Mysql
        | Duckdb
        | Bigquery
        | Ansi
        | Snowflake
        | Redshift
        | Glaredb
        | Oracle => atom_expr("DATE " + q)
      }
    }
    Time(s) => {
      let q = quote_simple_sql_string_for_dialect(s, ctx.dialect)
      match ctx.dialect {
        Oracle =>
          return Err(
            SqlError::new(
              UnsupportedFeature,
              "time literal is not supported in `sql.oracle` (Oracle 19c/21c has no standalone SQL TIME type)",
              span,
              hint="use a timestamp literal or string representation instead",
            ),
          )
        Sqlite => {
          let norm = match validate_sqlite_temporal(s, false, span) {
            Ok(v) => v
            Err(e) => return Err(e)
          }
          let nq = quote_simple_sql_string_for_dialect(norm, ctx.dialect)
          atom_expr("TIME(" + nq + ")")
        }
        Clickhouse => atom_expr(q)
        Mssql => atom_expr("CAST(" + q + " AS TIME)")
        Mysql if has_backslash_or_ctrl(s) =>
          atom_expr("CAST(" + q + " AS TIME)")
        Generic
        | Postgres
        | Mysql
        | Duckdb
        | Bigquery
        | Ansi
        | Snowflake
        | Redshift
        | Glaredb => atom_expr("TIME " + q)
      }
    }
    Timestamp(s) => {
      let q = quote_simple_sql_string_for_dialect(s, ctx.dialect)
      match ctx.dialect {
        Sqlite => {
          let norm = match validate_sqlite_temporal(s, true, span) {
            Ok(v) => v
            Err(e) => return Err(e)
          }
          let nq = quote_simple_sql_string_for_dialect(norm, ctx.dialect)
          atom_expr("DATETIME(" + nq + ")")
        }
        Clickhouse => {
          let mut has_dot = false
          for ch in s {
            if ch == '.' {
              has_dot = true
              break
            }
          }
          if has_dot {
            atom_expr("parseDateTime64BestEffort(" + q + ", 6)")
          } else {
            atom_expr("parseDateTimeBestEffort(" + q + ")")
          }
        }
        Mssql =>
          if timestamp_has_explicit_tz(s) {
            atom_expr("CAST(" + q + " AS DATETIMEOFFSET)")
          } else {
            atom_expr("CAST(" + q + " AS DATETIME2)")
          }
        Oracle => {
          let norm = match normalize_oracle_timestamp(s, span) {
            Ok(v) => v
            Err(e) => return Err(e)
          }
          let nq = quote_simple_sql_string_for_dialect(norm, Oracle)
          atom_expr("TIMESTAMP " + nq)
        }
        Postgres | Ansi | Redshift | Glaredb =>
          if timestamp_has_explicit_tz(s) {
            atom_expr("TIMESTAMP WITH TIME ZONE " + q)
          } else {
            atom_expr("TIMESTAMP " + q)
          }
        Snowflake =>
          if timestamp_has_explicit_tz(s) {
            atom_expr("TIMESTAMP_TZ " + q)
          } else {
            atom_expr("TIMESTAMP_NTZ " + q)
          }
        Mysql if has_backslash_or_ctrl(s) =>
          atom_expr("CAST(" + q + " AS DATETIME)")
        Generic | Mysql | Duckdb | Bigquery => atom_expr("TIMESTAMP " + q)
      }
    }
    ValueAndUnit(val, unit) =>
      match ctx.dialect {
        Mysql | Mssql =>
          return Err(
            SqlError::new(
              UnsupportedFeature,
              "standalone interval literal `\{val}\{unit}` is not supported in `\{ctx.dialect.as_str()}` (intervals are only valid in date `+`/`-` arithmetic)",
              span,
              hint="combine the interval with a date/timestamp expression using `+` or `-` (e.g. `dt + 3days`)",
            ),
          )
        _ =>
          match render_interval_literal(val, unit, ctx.dialect, span) {
            Ok(s) => atom_expr(s)
            Err(e) => return Err(e)
          }
      }
  }
  match ctx.budget.charge_bytes(utf8_byte_len(rendered.sql), span) {
    Ok(_) =>
      match lit {
        Bool(_) => Ok(rendered)
        _ => finish_scalar_expr(rendered, span, ctx)
      }
    Err(e) => Err(e)
  }
}

///|
fn parse_two_digits(chars : Array[Char], idx : Int32) -> Int32? {
  if idx < 0 || idx + 1 >= chars.length() {
    return None
  }
  if is_ascii_digit(chars[idx]) && is_ascii_digit(chars[idx + 1]) {
    Some(
      (chars[idx].to_int() - '0'.to_int()) * 10 +
      (chars[idx + 1].to_int() - '0'.to_int()),
    )
  } else {
    None
  }
}

///|
fn is_gregorian_leap_year(year : Int32) -> Bool {
  (year % 4 == 0 && year % 100 != 0) || year % 400 == 0
}

///|
fn gregorian_days_in_month(year : Int32, month : Int32) -> Int32 {
  match month {
    1 | 3 | 5 | 7 | 8 | 10 | 12 => 31
    4 | 6 | 9 | 11 => 30
    2 => if is_gregorian_leap_year(year) { 29 } else { 28 }
    _ => 0
  }
}

///|
fn parse_four_digits(chars : Array[Char], idx : Int32) -> Int32? {
  match (parse_two_digits(chars, idx), parse_two_digits(chars, idx + 2)) {
    (Some(hi), Some(lo)) => Some(hi * 100 + lo)
    _ => None
  }
}

///|
/// Validate `YYYY-MM-DD` calendar prefix for Oracle 19c/21c:
/// enforces proleptic Gregorian month/day & leap-year rules and rejects year `0000`
/// (ORA-01841: Oracle excludes year 0).
fn validate_oracle_calendar_date(
  chars : Array[Char],
  raw_s : String,
  kind_label : String,
  span : @syntax.Span,
) -> Result[Unit, SqlError] {
  if chars.length() < 10 || chars[4] != '-' || chars[7] != '-' {
    return Err(
      SqlError::new(
        UnsupportedExpression,
        "invalid \{kind_label} literal `\{raw_s}` for `sql.oracle`: malformed date prefix",
        span,
        hint="use `YYYY-MM-DD` with a valid Gregorian calendar date (year 0001..9999)",
      ),
    )
  }
  match
    (
      parse_four_digits(chars, 0),
      parse_two_digits(chars, 5),
      parse_two_digits(chars, 8),
    ) {
    (Some(year), Some(mo), Some(da)) => {
      if year == 0 {
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "\{kind_label} literal `\{raw_s}` uses year `0000`, which is not supported in `sql.oracle` (ORA-01841)",
            span,
            hint="use a year between 0001 and 9999 for `sql.oracle`",
          ),
        )
      }
      if mo < 1 || mo > 12 || da < 1 || da > gregorian_days_in_month(year, mo) {
        return Err(
          SqlError::new(
            UnsupportedExpression,
            "invalid \{kind_label} literal `\{raw_s}` for `sql.oracle`: invalid Gregorian calendar date",
            span,
            hint="use a valid Gregorian date (accounting for month lengths and leap years)",
          ),
        )
      }
      Ok(())
    }
    _ =>
      Err(
        SqlError::new(
          UnsupportedExpression,
          "invalid \{kind_label} literal `\{raw_s}` for `sql.oracle`: malformed date digits",
          span,
        ),
      )
  }
}

///|
fn validate_oracle_date_literal(
  s : String,
  span : @syntax.Span,
) -> Result[Unit, SqlError] {
  let chars : Array[Char] = []
  for ch in s {
    chars.push(ch)
  }
  if chars.length() != 10 {
    return Err(
      SqlError::new(
        UnsupportedExpression,
        "invalid date literal `\{s}` for `sql.oracle`: expected `YYYY-MM-DD`",
        span,
      ),
    )
  }
  validate_oracle_calendar_date(chars, s, "date", span)
}

///|
/// Validate Oracle 19c/21c signed timezone offset bounds (`-12:59..+14:00`, ORA-01874).
fn validate_oracle_timezone_offset(
  sign : Char,
  oh : Int32,
  om : Int32,
  raw_s : String,
  span : @syntax.Span,
) -> Result[Unit, SqlError] {
  if oh > 23 || om > 59 {
    return Err(
      SqlError::new(
        UnsupportedExpression,
        "invalid timestamp literal `\{raw_s}` for `sql.oracle`: timezone offset out of range",
        span,
      ),
    )
  }
  let signed_mins = if sign == '-' { -(oh * 60 + om) } else { oh * 60 + om }
  if signed_mins < -779 || signed_mins > 840 {
    return Err(
      SqlError::new(
        UnsupportedFeature,
        "timestamp literal `\{raw_s}` has timezone offset outside `sql.oracle` supported range `-12:59`..`+14:00` (ORA-01874)",
        span,
        hint="use a timezone offset between `-12:59` and `+14:00` or convert to UTC (`Z`)",
      ),
    )
  }
  Ok(())
}

///|
/// Structurally validate and normalize a PRQL timestamp literal for Oracle 19c/21c
/// `TIMESTAMP 'YYYY-MM-DD HH24:MI:SS[.FF9][±HH:MM]'` literals:
/// - validates Gregorian date (excl. year 0000 / ORA-01841) and separator (`T`/`t`/` `);
/// - parses `HH:MM`, supplies `:00` when seconds are omitted, caps fractional seconds to 1..9 digits;
/// - normalizes trailing `Z`/`z` to `+00:00` and 4-digit offsets `±HHMM` to `±HH:MM`, enforcing `-12:59..+14:00` (ORA-01874);
/// - returns a structured `SqlError` on malformed or out-of-range inputs (including hand-built RQ).
fn normalize_oracle_timestamp(
  s : String,
  span : @syntax.Span,
) -> Result[String, SqlError] {
  let chars : Array[Char] = []
  for ch in s {
    chars.push(ch)
  }
  let n = chars.length()
  let bad = fn(reason : String) -> Result[String, SqlError] {
    Err(
      SqlError::new(
        UnsupportedExpression,
        "invalid timestamp literal `\{s}` for `sql.oracle`: \{reason}",
        span,
        hint="use `YYYY-MM-DDTHH:MM[:SS][.fraction][Z|±HH:MM]` format",
      ),
    )
  }
  // Minimum valid: `YYYY-MM-DDTHH:MM` (16 chars).
  if n < 16 {
    return bad("expected `YYYY-MM-DDTHH:MM[:SS]`")
  }
  match validate_oracle_calendar_date(chars, s, "timestamp", span) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  if chars[10] != 'T' && chars[10] != 't' && chars[10] != ' ' {
    return bad("expected `T` or space between date and time")
  }
  // Validate `HH:MM`.
  if chars[13] != ':' {
    return bad("expected `:` between hour and minute")
  }
  match (parse_two_digits(chars, 11), parse_two_digits(chars, 14)) {
    (Some(hh), Some(mi)) if hh <= 23 && mi <= 59 => ()
    _ => return bad("hour or minute out of range")
  }
  let sb = StringBuilder()
  for i in 0..<10 {
    sb.write_char(chars[i])
  }
  sb.write_char(' ')
  for i in 11..<16 {
    sb.write_char(chars[i])
  }
  let mut idx : Int32 = 16
  // Optional `:SS`, supplying `:00` when omitted.
  if idx < n && chars[idx] == ':' {
    match parse_two_digits(chars, idx + 1) {
      Some(sec) if sec <= 59 => {
        sb.write_char(':')
        sb.write_char(chars[idx + 1])
        sb.write_char(chars[idx + 2])
        idx += 3
      }
      _ => return bad("invalid seconds component")
    }
  } else {
    sb.write_string(":00")
    if idx < n && chars[idx] == '.' {
      return bad("fractional seconds require explicit `:SS`")
    }
  }
  // Optional fractional seconds `.digits` (Oracle supports 1..9 fractional digits).
  if idx < n && chars[idx] == '.' {
    sb.write_char('.')
    idx += 1
    let frac_start = idx
    while idx < n && is_ascii_digit(chars[idx]) {
      sb.write_char(chars[idx])
      idx += 1
    }
    let frac_len = idx - frac_start
    if frac_len == 0 {
      return bad("missing digits after fractional decimal point")
    }
    if frac_len > 9 {
      return bad(
        "fractional seconds exceed Oracle's maximum precision of 9 digits",
      )
    }
  }
  // Optional timezone suffix: `Z`/`z`, `±HH:MM`, or `±HHMM`.
  if idx < n {
    let tz_ch = chars[idx]
    if (tz_ch == 'Z' || tz_ch == 'z') && idx + 1 == n {
      sb.write_string("+00:00")
      idx += 1
    } else if tz_ch == '+' || tz_ch == '-' {
      let rem = n - idx
      if rem == 6 && chars[idx + 3] == ':' {
        match
          (parse_two_digits(chars, idx + 1), parse_two_digits(chars, idx + 4)) {
          (Some(oh), Some(om)) => {
            match validate_oracle_timezone_offset(tz_ch, oh, om, s, span) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
            sb.write_char(tz_ch)
            sb.write_char(chars[idx + 1])
            sb.write_char(chars[idx + 2])
            sb.write_char(':')
            sb.write_char(chars[idx + 4])
            sb.write_char(chars[idx + 5])
            idx = n
          }
          _ => return bad("timezone offset out of range")
        }
      } else if rem == 5 {
        match
          (parse_two_digits(chars, idx + 1), parse_two_digits(chars, idx + 3)) {
          (Some(oh), Some(om)) => {
            match validate_oracle_timezone_offset(tz_ch, oh, om, s, span) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
            sb.write_char(tz_ch)
            sb.write_char(chars[idx + 1])
            sb.write_char(chars[idx + 2])
            sb.write_char(':')
            sb.write_char(chars[idx + 3])
            sb.write_char(chars[idx + 4])
            idx = n
          }
          _ => return bad("timezone offset out of range")
        }
      } else {
        return bad("malformed timezone offset")
      }
    } else {
      return bad("unexpected trailing characters")
    }
  }
  if idx != n {
    return bad("unexpected trailing characters")
  }
  Ok(sb.to_string())
}

///|
/// Validate and normalize a PRQL time/timestamp literal for SQLite `TIME()`/`DATETIME()`:
/// - uppercases `'t'`/`'z'` and inserts `':'` into trailing 4-digit offsets (`+0800` -> `+08:00`);
/// - rejects fractional seconds without explicit `:SS` (e.g. `12:30.5`) and timezone offsets outside
///   SQLite's supported `-14:59..+14:59` range, which SQLite would otherwise silently evaluate to `NULL`.
fn validate_sqlite_temporal(
  s : String,
  is_timestamp : Bool,
  span : @syntax.Span,
) -> Result[String, SqlError] {
  let norm = normalize_sqlite_temporal(s)
  let chars : Array[Char] = []
  for ch in norm {
    chars.push(ch)
  }
  let n = chars.length()
  let mut time_start = 0
  if is_timestamp {
    let mut found_t = -1
    for i in 0..<n {
      if chars[i] == 'T' || chars[i] == ' ' {
        found_t = i
        break
      }
    }
    if found_t >= 0 {
      time_start = found_t + 1
    }
  }
  // Check whether fractional seconds appear without `:SS`.
  let mut colon_count = 0
  for i in time_start..<n {
    let ch = chars[i]
    if ch == '+' || ch == '-' || ch == 'Z' {
      break
    }
    if ch == ':' {
      colon_count += 1
    } else if ch == '.' && colon_count < 2 {
      return Err(
        SqlError::new(
          UnsupportedFeature,
          "temporal literal `\{s}` has fractional seconds without explicit seconds component, which evaluates to NULL in `sql.sqlite`",
          span,
          hint="include explicit seconds before fractional digits (e.g. `12:30:00.5`)",
        ),
      )
    }
  }
  // Check SQLite timezone offset limit: `[-14:59, +14:59]` (offsets >= 15:00 evaluate to NULL).
  if n >= 6 &&
    (chars[n - 6] == '+' || chars[n - 6] == '-') &&
    is_ascii_digit(chars[n - 5]) &&
    is_ascii_digit(chars[n - 4]) &&
    chars[n - 3] == ':' &&
    is_ascii_digit(chars[n - 2]) &&
    is_ascii_digit(chars[n - 1]) {
    let oh = (chars[n - 5].to_int() - '0'.to_int()) * 10 +
      (chars[n - 4].to_int() - '0'.to_int())
    let om = (chars[n - 2].to_int() - '0'.to_int()) * 10 +
      (chars[n - 1].to_int() - '0'.to_int())
    if oh > 14 || om > 59 {
      let kind_label = if is_timestamp { "timestamp" } else { "time" }
      return Err(
        SqlError::new(
          UnsupportedFeature,
          "\{kind_label} literal `\{s}` has timezone offset outside `sql.sqlite` supported range `-14:59`..`+14:59`",
          span,
          hint="use an offset within `-14:59`..`+14:59` or convert the literal to UTC (`Z`)",
        ),
      )
    }
  }
  Ok(norm)
}

///|
/// Normalize a PRQL time/timestamp literal for SQLite `TIME()`/`DATETIME()`:
/// uppercase `'t'`/`'z'` and insert `':'` into trailing 4-digit timezone offsets
/// (`+0800` -> `+08:00`) so SQLite does not silently evaluate them to `NULL`.
fn normalize_sqlite_temporal(s : String) -> String {
  let chars : Array[Char] = []
  for ch in s {
    chars.push(ch)
  }
  let n = chars.length()
  if n == 0 {
    return s
  }
  for i in 0..<n {
    if chars[i] == 't' {
      chars[i] = 'T'
    }
  }
  if chars[n - 1] == 'z' {
    chars[n - 1] = 'Z'
  }
  let insert_colon = n >= 5 &&
    (chars[n - 5] == '+' || chars[n - 5] == '-') &&
    is_ascii_digit(chars[n - 4]) &&
    is_ascii_digit(chars[n - 3]) &&
    is_ascii_digit(chars[n - 2]) &&
    is_ascii_digit(chars[n - 1])
  let sb = StringBuilder()
  for i in 0..<n {
    if insert_colon && i == n - 2 {
      sb.write_char(':')
    }
    sb.write_char(chars[i])
  }
  sb.to_string()
}

///|
/// Return `true` if a PRQL timestamp string carries an explicit timezone designator
/// (`Z`/`z` or trailing `+HH[:MM]`/`-HH[:MM]` after the `T`/` ` date-time separator).
fn timestamp_has_explicit_tz(s : String) -> Bool {
  let mut after_sep = false
  for ch in s {
    if !after_sep {
      if ch == 'T' || ch == 't' || ch == ' ' {
        after_sep = true
      }
    } else if ch == 'Z' || ch == 'z' || ch == '+' || ch == '-' {
      return true
    }
  }
  false
}

///|
/// Resolve an `@rq.Expr` through inlined bindings (cycle-safe) to check whether it is a direct
/// `Literal(ValueAndUnit(val, unit))` interval operand for MySQL date `+`/`-` arithmetic.
fn resolve_mysql_interval_literal(
  expr : @rq.Expr,
  bindings : Map[Int32, ColBinding],
  visiting : Array[Int32],
) -> (String, String, @syntax.Span)? {
  match expr.kind {
    Literal(ValueAndUnit(val, unit)) => Some((val, unit, expr.span))
    ColumnRef(cid) =>
      if visiting.contains(cid) {
        None
      } else {
        match bindings.get(cid) {
          Some(Inline(inner)) => {
            visiting.push(cid)
            let res = resolve_mysql_interval_literal(inner, bindings, visiting)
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
fn is_float_cast_type(raw_ty : String) -> Bool {
  let lower = ascii_to_lower(trim_ascii_ws(raw_ty))
  match lower {
    "float"
    | "float32"
    | "float64"
    | "float4"
    | "float8"
    | "double"
    | "double precision"
    | "real" => true
    _ =>
      match lower.find("(") {
        Some(lp) if lower.has_suffix(")") => {
          let base = trim_ascii_ws(lower[0:lp].to_owned())
          base == "float" || base == "double" || base == "real"
        }
        _ => false
      }
  }
}

///|
fn is_decimal_cast_type(raw_ty : String) -> Bool {
  let lower = ascii_to_lower(trim_ascii_ws(raw_ty))
  match lower {
    "decimal" | "numeric" | "bignumeric" | "dec" => true
    _ =>
      match lower.find("(") {
        Some(lp) if lower.has_suffix(")") => {
          let base = trim_ascii_ws(lower[0:lp].to_owned())
          base == "decimal" || base == "numeric" || base == "bignumeric"
        }
        _ => false
      }
  }
}

///|
fn expr_is_statically_decimal(
  expr : @rq.Expr,
  bindings : Map[Int32, ColBinding],
  visiting : Array[Int32],
) -> Bool {
  match expr.kind {
    Cast(_, ty) => is_decimal_cast_type(ty)
    Unary(Neg | Pos, inner) =>
      expr_is_statically_decimal(inner, bindings, visiting)
    ColumnRef(cid) =>
      if visiting.contains(cid) {
        false
      } else {
        match bindings.get(cid) {
          Some(Inline(inner)) => {
            visiting.push(cid)
            let res = expr_is_statically_decimal(inner, bindings, visiting)
            let _ = visiting.pop()
            res
          }
          _ => false
        }
      }
    _ => false
  }
}

///|
/// Return `true` when `expr` is statically floating-point (covering literals, casts, float operators,
/// float-returning/preserving builtins, `Case`, `Coalesce`, inline computes, and CTE-propagated
/// `known_float_cids`). Used for BigQuery/DuckDB `DivInt` and BigQuery `PARTITION BY` validation.
fn expr_is_statically_float(
  expr : @rq.Expr,
  bindings : Map[Int32, ColBinding],
  known_float_cids : Map[Int32, Bool],
  visiting : Array[Int32],
) -> Bool {
  match expr.kind {
    Literal(Float(_)) => true
    Unary(Neg | Pos, inner) =>
      expr_is_statically_float(inner, bindings, known_float_cids, visiting)
    Binary(DivFloat | Pow, _, _) => true
    Binary(Add | Sub | Mul | Mod | Coalesce, l, r) =>
      expr_is_statically_float(l, bindings, known_float_cids, visiting) ||
      expr_is_statically_float(r, bindings, known_float_cids, visiting)
    Cast(_, ty) => is_float_cast_type(ty)
    BuiltinCall(name, args) =>
      match name {
        "std.math.sqrt"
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
        | "std.math.log"
        | "std.average"
        | "std.stddev" => true
        "std.math.floor" | "std.math.ceil" =>
          // In BigQuery and DuckDB, `FLOOR`/`CEIL` return FLOAT64/DOUBLE even for integer inputs
          // (only preserving DECIMAL/NUMERIC when the input is explicitly decimal).
          args.length() == 1 &&
          !expr_is_statically_decimal(args[0], bindings, [])
        "std.math.round" =>
          // In BigQuery and DuckDB, `ROUND` returns FLOAT64/DOUBLE for integer & float inputs
          // (preserving DECIMAL/NUMERIC only when the value operand is explicitly decimal).
          (
            args.length() == 1 &&
            !expr_is_statically_decimal(args[0], bindings, [])
          ) ||
          (
            args.length() == 2 &&
            !expr_is_statically_decimal(args[1], bindings, [])
          )
        "std.coalesce" => {
          for a in args {
            if expr_is_statically_float(a, bindings, known_float_cids, visiting) {
              return true
            }
          }
          false
        }
        "std.math.abs"
        | "std.min"
        | "std.max"
        | "std.sum"
        | "std.first"
        | "std.last" =>
          args.length() == 1 &&
          expr_is_statically_float(
            args[0],
            bindings,
            known_float_cids,
            visiting,
          )
        "std.lag" | "std.lead" =>
          args.length() == 2 &&
          expr_is_statically_float(
            args[1],
            bindings,
            known_float_cids,
            visiting,
          )
        _ => false
      }
    Case(branches, otherwise) => {
      for br in branches {
        let (_, v) = br
        if expr_is_statically_float(v, bindings, known_float_cids, visiting) {
          return true
        }
      }
      match otherwise {
        Some(o) =>
          expr_is_statically_float(o, bindings, known_float_cids, visiting)
        None => false
      }
    }
    ColumnRef(cid) =>
      if known_float_cids.contains(cid) {
        true
      } else if visiting.contains(cid) {
        false
      } else {
        match bindings.get(cid) {
          Some(Inline(inner)) => {
            visiting.push(cid)
            let res = expr_is_statically_float(
              inner, bindings, known_float_cids, visiting,
            )
            let _ = visiting.pop()
            res
          }
          Some(InlineWindow(comp)) => {
            visiting.push(cid)
            let res = expr_is_statically_float(
              comp.expr,
              bindings,
              known_float_cids,
              visiting,
            )
            let _ = visiting.pop()
            res
          }
          _ => false
        }
      }
    _ => false
  }
}

///|
/// Translate a PRQL chrono/strftime format string literal into a PostgreSQL `TO_CHAR` pattern.
/// Inserts `""` zero-width literal boundaries between adjacent tokens so `%S%S` (`SS""SS`) or
/// `%y%y` (`YY""YY`) never merge into unintended tokens (`SSSS`, `YYYY`), and rejects unsupported
/// specifiers with `UnsupportedFeature`.
fn translate_chrono_to_pg_to_char(
  fmt : String,
  span : @syntax.Span,
) -> Result[String, SqlError] {
  let chars : Array[Char] = []
  for ch in fmt {
    chars.push(ch)
  }
  let n = chars.length()
  let out = StringBuilder()
  let lit_buf : Array[Char] = []
  let mut lit_needs_quote = false
  let mut prev_was_token = false
  let flush_lit = fn() -> Unit {
    if lit_buf.is_empty() {
      return
    }
    if !lit_needs_quote {
      for c in lit_buf {
        out.write_char(c)
      }
    } else {
      out.write_char('"')
      for c in lit_buf {
        if c == '"' {
          out.write_string("\\\"")
        } else if c == '\\' {
          out.write_string("\\\\")
        } else {
          out.write_char(c)
        }
      }
      out.write_char('"')
    }
    lit_buf.clear()
    lit_needs_quote = false
    prev_was_token = false
  }
  let mut i : Int32 = 0
  while i < n {
    let ch = chars[i]
    if ch == '%' {
      if i + 1 >= n {
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "trailing `%` in `date.to_text` format string is not supported in `sql.postgres`",
            span,
          ),
        )
      }
      let spec = chars[i + 1]
      if spec == '%' {
        lit_buf.push('%')
        i += 2
        continue
      }
      let pg_tok : String? = match spec {
        'Y' => Some("YYYY")
        'y' => Some("YY")
        'm' => Some("MM")
        'd' => Some("DD")
        'H' => Some("HH24")
        'I' => Some("HH12")
        'M' => Some("MI")
        'S' => Some("SS")
        'p' => Some("AM")
        'b' => Some("Mon")
        'B' => Some("FMMonth")
        'a' => Some("Dy")
        'A' => Some("FMDay")
        'j' => Some("DDD")
        'D' => Some("MM/DD/YY")
        'F' => Some("YYYY-MM-DD")
        'T' => Some("HH24:MI:SS")
        'R' => Some("HH24:MI")
        'V' => Some("IW")
        'G' => Some("IYYY")
        'u' => Some("ID")
        _ => None
      }
      match pg_tok {
        Some(tok) => {
          flush_lit()
          if prev_was_token {
            out.write_string("\"\"")
          }
          out.write_string(tok)
          prev_was_token = true
          i += 2
        }
        None =>
          return Err(
            SqlError::new(
              UnsupportedFeature,
              "unsupported `date.to_text` format specifier `%\{spec}` for `sql.postgres` `TO_CHAR`",
              span,
              hint="use standard directives such as `%Y`, `%m`, `%d`, `%H`, `%M`, `%S`",
            ),
          )
      }
    } else {
      if (ch >= 'a' && ch <= 'z') ||
        (ch >= 'A' && ch <= 'Z') ||
        ch == '"' ||
        ch == '\\' {
        lit_needs_quote = true
      }
      lit_buf.push(ch)
      i += 1
    }
  }
  flush_lit()
  Ok(out.to_string())
}

///|
/// Translate a PRQL chrono/strftime format string literal into a MySQL `DATE_FORMAT` pattern
/// (e.g. `%M` minutes -> `%i`, `%B` month name -> `%M`, `%A` weekday -> `%W`, `%F` -> `%Y-%m-%d`).
/// Rejects unsupported specifiers (such as `%u`, `%Z`) with `UnsupportedFeature`.
fn translate_chrono_to_mysql_date_format(
  fmt : String,
  span : @syntax.Span,
) -> Result[String, SqlError] {
  let chars : Array[Char] = []
  for ch in fmt {
    chars.push(ch)
  }
  let n = chars.length()
  let out = StringBuilder()
  let mut i : Int32 = 0
  while i < n {
    let ch = chars[i]
    if ch == '%' {
      if i + 1 >= n {
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "trailing `%` in `date.to_text` format string is not supported in `sql.mysql`",
            span,
          ),
        )
      }
      let spec = chars[i + 1]
      let my_tok : String? = match spec {
        '%' => Some("%%")
        'Y' => Some("%Y")
        'y' => Some("%y")
        'm' => Some("%m")
        'd' => Some("%d")
        'H' => Some("%H")
        'I' => Some("%I")
        'M' => Some("%i")
        'S' => Some("%S")
        'p' => Some("%p")
        'b' => Some("%b")
        'B' => Some("%M")
        'a' => Some("%a")
        'A' => Some("%W")
        'j' => Some("%j")
        'D' => Some("%m/%d/%y")
        'F' => Some("%Y-%m-%d")
        'T' => Some("%T")
        'R' => Some("%H:%i")
        'V' => Some("%v")
        'G' => Some("%x")
        'w' => Some("%w")
        _ => None
      }
      match my_tok {
        Some(tok) => {
          out.write_string(tok)
          i += 2
        }
        None =>
          return Err(
            SqlError::new(
              UnsupportedFeature,
              "unsupported `date.to_text` format specifier `%\{spec}` for `sql.mysql` `DATE_FORMAT`",
              span,
              hint="use standard directives such as `%Y`, `%m`, `%d`, `%H`, `%M`, `%S`",
            ),
          )
      }
    } else {
      out.write_char(ch)
      i += 1
    }
  }
  Ok(out.to_string())
}

///|
/// Return `true` when `expr` (expanding `Inline` bindings cycle-safely) contains no
/// column/window/s-string reference — i.e. is a pure constant forbidden in BigQuery `PARTITION BY`.
fn binding_expr_is_pure_constant(
  expr : @rq.Expr,
  bindings : Map[Int32, ColBinding],
  visiting : Array[Int32],
) -> Bool {
  match expr.kind {
    Literal(_) | Param(_) => true
    SString(_) => false
    ColumnRef(cid) =>
      if visiting.contains(cid) {
        false
      } else {
        match bindings.get(cid) {
          Some(Inline(inner)) => {
            visiting.push(cid)
            let res = binding_expr_is_pure_constant(inner, bindings, visiting)
            let _ = visiting.pop()
            res
          }
          Some(Source(_, _)) | Some(InlineWindow(_)) | None => false
        }
      }
    Unary(_, inner) | Cast(inner, _) =>
      binding_expr_is_pure_constant(inner, bindings, visiting)
    Binary(_, l, r) =>
      binding_expr_is_pure_constant(l, bindings, visiting) &&
      binding_expr_is_pure_constant(r, bindings, visiting)
    BuiltinCall(_, args) | Array(args) => {
      for a in args {
        if !binding_expr_is_pure_constant(a, bindings, visiting) {
          return false
        }
      }
      true
    }
    Case(branches, otherwise) => {
      for br in branches {
        let (c, v) = br
        if !binding_expr_is_pure_constant(c, bindings, visiting) ||
          !binding_expr_is_pure_constant(v, bindings, visiting) {
          return false
        }
      }
      match otherwise {
        Some(o) => binding_expr_is_pure_constant(o, bindings, visiting)
        None => true
      }
    }
    FString(parts) => {
      for p in parts {
        match p {
          Literal(_) => ()
          Expr(e, _) =>
            if !binding_expr_is_pure_constant(e, bindings, visiting) {
              return false
            }
        }
      }
      true
    }
    Range(s_opt, e_opt) => {
      let s_ok = match s_opt {
        Some(s) => binding_expr_is_pure_constant(s, bindings, visiting)
        None => true
      }
      let e_ok = match e_opt {
        Some(e) => binding_expr_is_pure_constant(e, bindings, visiting)
        None => true
      }
      s_ok && e_ok
    }
  }
}

///|

///|
/// Translate a PRQL chrono/strftime format string literal into a SQL Server .NET `FORMAT` pattern.
fn translate_chrono_to_mssql_format(
  fmt : String,
  span : @syntax.Span,
) -> Result[String, SqlError] {
  let chars : Array[Char] = []
  for ch in fmt {
    chars.push(ch)
  }
  let n = chars.length()
  let out = StringBuilder()
  let mut i : Int32 = 0
  let write_lit_char = fn(c : Char) -> Unit {
    if (c >= 'a' && c <= 'z') ||
      (c >= 'A' && c <= 'Z') ||
      c == ':' ||
      c == '/' ||
      c == '\\' ||
      c == '%' ||
      c == '\'' ||
      c == '"' {
      out.write_char('\\')
    }
    out.write_char(c)
  }
  while i < n {
    let ch = chars[i]
    if ch == '%' {
      if i + 1 >= n {
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "trailing `%` in `date.to_text` format string is not supported in `sql.mssql`",
            span,
          ),
        )
      }
      let spec = chars[i + 1]
      if spec == '%' {
        write_lit_char('%')
        i += 2
        continue
      }
      let dot_tok : String? = match spec {
        'Y' => Some("yyyy")
        'y' => Some("yy")
        'm' => Some("MM")
        'd' => Some("dd")
        'H' => Some("HH")
        'I' => Some("hh")
        'M' => Some("mm")
        'S' => Some("ss")
        'p' => Some("tt")
        'b' => Some("MMM")
        'B' => Some("MMMM")
        'a' => Some("ddd")
        'A' => Some("dddd")
        'F' => Some("yyyy-MM-dd")
        'T' => Some("HH\\:mm\\:ss")
        'R' => Some("HH\\:mm")
        _ => None
      }
      match dot_tok {
        Some(tok) => {
          out.write_string(tok)
          i += 2
        }
        None =>
          return Err(
            SqlError::new(
              UnsupportedFeature,
              "unsupported `date.to_text` format specifier `%\{spec}` for `sql.mssql` `FORMAT`",
              span,
              hint="use standard directives such as `%Y`, `%m`, `%d`, `%H`, `%M`, `%S`",
            ),
          )
      }
    } else {
      write_lit_char(ch)
      i += 1
    }
  }
  Ok(out.to_string())
}

///|
/// Translate a PRQL chrono/strftime format string literal into an Oracle 19c/21c `TO_CHAR` pattern.
/// Rejects `"` in literals and adjacent tokens that would ambiguously merge without a separator.
fn translate_chrono_to_oracle_to_char(
  fmt : String,
  span : @syntax.Span,
) -> Result[String, SqlError] {
  let chars : Array[Char] = []
  for ch in fmt {
    chars.push(ch)
  }
  let n = chars.length()
  let out = StringBuilder()
  let lit_buf : Array[Char] = []
  let mut lit_needs_quote = false
  let mut prev_tok = ""
  let flush_lit = fn() -> Result[Unit, SqlError] {
    if lit_buf.is_empty() {
      return Ok(())
    }
    if !lit_needs_quote {
      for c in lit_buf {
        out.write_char(c)
      }
    } else {
      for c in lit_buf {
        if c == '"' {
          return Err(
            SqlError::new(
              UnsupportedFeature,
              "double quote `\"` literal in `date.to_text` is not supported in `sql.oracle` `TO_CHAR`",
              span,
            ),
          )
        }
      }
      out.write_char('"')
      for c in lit_buf {
        out.write_char(c)
      }
      out.write_char('"')
    }
    lit_buf.clear()
    lit_needs_quote = false
    prev_tok = ""
    Ok(())
  }
  let mut i : Int32 = 0
  while i < n {
    let ch = chars[i]
    if ch == '%' {
      if i + 1 >= n {
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "trailing `%` in `date.to_text` format string is not supported in `sql.oracle`",
            span,
          ),
        )
      }
      let spec = chars[i + 1]
      if spec == '%' {
        lit_buf.push('%')
        lit_needs_quote = true
        i += 2
        continue
      }
      let ora_tok : String? = match spec {
        'Y' => Some("YYYY")
        'y' => Some("YY")
        'm' => Some("MM")
        'd' => Some("DD")
        'H' => Some("HH24")
        'I' => Some("HH12")
        'M' => Some("MI")
        'S' => Some("SS")
        'p' => Some("AM")
        'b' => Some("Mon")
        'B' => Some("FMMonth")
        'a' => Some("Dy")
        'A' => Some("FMDay")
        'j' => Some("DDD")
        'F' => Some("YYYY-MM-DD")
        'T' => Some("HH24:MI:SS")
        'R' => Some("HH24:MI")
        'V' => Some("IW")
        'G' => Some("IYYY")
        _ => None
      }
      match ora_tok {
        Some(tok) => {
          match flush_lit() {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
          let ambiguous_merge = (prev_tok == "YY" && tok.has_prefix("Y")) ||
            (prev_tok == "DD" && tok.has_prefix("D")) ||
            (prev_tok == "SS" && tok.has_prefix("S"))
          if ambiguous_merge {
            return Err(
              SqlError::new(
                UnsupportedFeature,
                "adjacent `date.to_text` tokens `\{prev_tok}` and `\{tok}` cannot be concatenated without a separator in `sql.oracle` `TO_CHAR`",
                span,
              ),
            )
          }
          out.write_string(tok)
          prev_tok = tok
          i += 2
        }
        None =>
          return Err(
            SqlError::new(
              UnsupportedFeature,
              "unsupported `date.to_text` format specifier `%\{spec}` for `sql.oracle` `TO_CHAR`",
              span,
              hint="use standard directives such as `%Y`, `%m`, `%d`, `%H`, `%M`, `%S`",
            ),
          )
      }
    } else {
      if ch == '"' {
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "double quote `\"` literal in `date.to_text` is not supported in `sql.oracle` `TO_CHAR`",
            span,
          ),
        )
      }
      if (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || ch == '\\' {
        lit_needs_quote = true
      }
      lit_buf.push(ch)
      i += 1
    }
  }
  match flush_lit() {
    Ok(_) => Ok(out.to_string())
    Err(e) => Err(e)
  }
}

///|
fn render_unary(
  op : @rq.UnaryOp,
  inner : @rq.Expr,
  span : @syntax.Span,
  ctx : ExprRenderCtx,
) -> Result[RenderedExpr, SqlError] {
  let child_ctx = match op {
    Not =>
      match enter_pred_as_scalar_ctx([inner], false, span, ctx) {
        Ok(c) => with_predicate_ctx(c)
        Err(e) => return Err(e)
      }
    Neg | Pos => with_scalar_ctx(ctx)
  }
  let r = match render_expr(inner, child_ctx) {
    Ok(v) => v
    Err(e) => return Err(e)
  }
  if ctx.validate_only {
    return Ok(atom_expr("0"))
  }
  match op {
    Neg => {
      // Strictly parenthesize `-(-x)` and `-(+x)` so `--` SQL line comments can never form.
      let body = if r.prec < PREC_UNARY ||
        r.starts_with_minus ||
        r.starts_with_plus {
        "(" + r.sql + ")"
      } else {
        r.sql
      }
      match ctx.budget.charge_bytes(3, span) {
        Ok(_) =>
          finish_scalar_expr(
            {
              sql: "-" + body,
              prec: PREC_UNARY,
              starts_with_minus: true,
              starts_with_plus: false,
            },
            span,
            ctx,
          )
        Err(e) => Err(e)
      }
    }
    Pos => {
      let body = if r.prec < PREC_UNARY ||
        r.starts_with_minus ||
        r.starts_with_plus {
        "(" + r.sql + ")"
      } else {
        r.sql
      }
      match ctx.budget.charge_bytes(3, span) {
        Ok(_) =>
          finish_scalar_expr(
            {
              sql: "+" + body,
              prec: PREC_UNARY,
              starts_with_minus: false,
              starts_with_plus: true,
            },
            span,
            ctx,
          )
        Err(e) => Err(e)
      }
    }
    Not => {
      let body = if r.prec < PREC_ATOM { "(" + r.sql + ")" } else { r.sql }
      match ctx.budget.charge_bytes(6, span) {
        Ok(_) =>
          finish_predicate_expr(
            {
              sql: "NOT " + body,
              prec: PREC_NOT,
              starts_with_minus: false,
              starts_with_plus: false,
            },
            false,
            span,
            ctx,
          )
        Err(e) => Err(e)
      }
    }
  }
}

///|
/// Flatten left/right nested `Binary(Coalesce, ...)` chains into a single `COALESCE(...)`.
fn collect_coalesce_args(expr : @rq.Expr, out : Array[@rq.Expr]) -> Unit {
  match expr.kind {
    Binary(Coalesce, l, r) => {
      collect_coalesce_args(l, out)
      collect_coalesce_args(r, out)
    }
    _ => out.push(expr)
  }
}

///|
fn render_binary(
  op : @syntax.BinaryOp,
  lhs : @rq.Expr,
  rhs : @rq.Expr,
  span : @syntax.Span,
  ctx : ExprRenderCtx,
) -> Result[RenderedExpr, SqlError] {
  let scalar_ctx = with_scalar_ctx(ctx)
  let pred_ctx = with_predicate_ctx(ctx)
  match op {
    Eq =>
      if is_null_literal(rhs) {
        let base_ctx = match enter_pred_as_scalar_ctx([lhs], true, span, ctx) {
          Ok(c) => c
          Err(e) => return Err(e)
        }
        let l = match render_expr(lhs, with_scalar_ctx(base_ctx)) {
          Ok(v) => v
          Err(e) => return Err(e)
        }
        if ctx.validate_only {
          return Ok(atom_expr("0"))
        }
        let l_sql = if l.prec <= PREC_CMP { "(" + l.sql + ")" } else { l.sql }
        match ctx.budget.charge_bytes(10, span) {
          Ok(_) =>
            finish_predicate_expr(
              {
                sql: l_sql + " IS NULL",
                prec: PREC_CMP,
                starts_with_minus: l.prec > PREC_CMP && l.starts_with_minus,
                starts_with_plus: l.prec > PREC_CMP && l.starts_with_plus,
              },
              true,
              span,
              ctx,
            )
          Err(e) => Err(e)
        }
      } else if is_null_literal(lhs) {
        let base_ctx = match enter_pred_as_scalar_ctx([rhs], true, span, ctx) {
          Ok(c) => c
          Err(e) => return Err(e)
        }
        let r = match render_expr(rhs, with_scalar_ctx(base_ctx)) {
          Ok(v) => v
          Err(e) => return Err(e)
        }
        if ctx.validate_only {
          return Ok(atom_expr("0"))
        }
        let r_sql = if r.prec <= PREC_CMP { "(" + r.sql + ")" } else { r.sql }
        match ctx.budget.charge_bytes(10, span) {
          Ok(_) =>
            finish_predicate_expr(
              {
                sql: r_sql + " IS NULL",
                prec: PREC_CMP,
                starts_with_minus: r.prec > PREC_CMP && r.starts_with_minus,
                starts_with_plus: r.prec > PREC_CMP && r.starts_with_plus,
              },
              true,
              span,
              ctx,
            )
          Err(e) => Err(e)
        }
      } else {
        // Simplify 3-valued-equivalent comparisons between known-boolean expressions and boolean literals
        // on dialects without native SQL booleans to avoid exponential `CASE` nesting.
        if dialect_lacks_bool_expr(ctx.dialect) {
          match (lhs.kind, rhs.kind) {
            (Literal(Bool(a)), Literal(Bool(b))) =>
              return render_literal(Bool(a == b), span, ctx)
            (Literal(Bool(b)), _) if expr_is_known_boolean(rhs, ctx.bindings, []) =>
              return if b {
                render_expr(rhs, ctx)
              } else {
                render_unary(Not, rhs, span, ctx)
              }
            (_, Literal(Bool(b))) if expr_is_known_boolean(lhs, ctx.bindings, []) =>
              return if b {
                render_expr(lhs, ctx)
              } else {
                render_unary(Not, lhs, span, ctx)
              }
            _ => ()
          }
        }
        let base_ctx = match
          enter_pred_as_scalar_ctx([lhs, rhs], false, span, ctx) {
          Ok(c) => c
          Err(e) => return Err(e)
        }
        match
          render_infix(
            " = ",
            PREC_CMP,
            true,
            false,
            lhs,
            rhs,
            span,
            with_scalar_ctx(base_ctx),
          ) {
          Ok(r) => finish_predicate_expr(r, false, span, ctx)
          Err(e) => Err(e)
        }
      }
    Ne =>
      if is_null_literal(rhs) {
        let base_ctx = match enter_pred_as_scalar_ctx([lhs], true, span, ctx) {
          Ok(c) => c
          Err(e) => return Err(e)
        }
        let l = match render_expr(lhs, with_scalar_ctx(base_ctx)) {
          Ok(v) => v
          Err(e) => return Err(e)
        }
        if ctx.validate_only {
          return Ok(atom_expr("0"))
        }
        let l_sql = if l.prec <= PREC_CMP { "(" + l.sql + ")" } else { l.sql }
        match ctx.budget.charge_bytes(14, span) {
          Ok(_) =>
            finish_predicate_expr(
              {
                sql: l_sql + " IS NOT NULL",
                prec: PREC_CMP,
                starts_with_minus: l.prec > PREC_CMP && l.starts_with_minus,
                starts_with_plus: l.prec > PREC_CMP && l.starts_with_plus,
              },
              true,
              span,
              ctx,
            )
          Err(e) => Err(e)
        }
      } else if is_null_literal(lhs) {
        let base_ctx = match enter_pred_as_scalar_ctx([rhs], true, span, ctx) {
          Ok(c) => c
          Err(e) => return Err(e)
        }
        let r = match render_expr(rhs, with_scalar_ctx(base_ctx)) {
          Ok(v) => v
          Err(e) => return Err(e)
        }
        if ctx.validate_only {
          return Ok(atom_expr("0"))
        }
        let r_sql = if r.prec <= PREC_CMP { "(" + r.sql + ")" } else { r.sql }
        match ctx.budget.charge_bytes(14, span) {
          Ok(_) =>
            finish_predicate_expr(
              {
                sql: r_sql + " IS NOT NULL",
                prec: PREC_CMP,
                starts_with_minus: r.prec > PREC_CMP && r.starts_with_minus,
                starts_with_plus: r.prec > PREC_CMP && r.starts_with_plus,
              },
              true,
              span,
              ctx,
            )
          Err(e) => Err(e)
        }
      } else {
        if dialect_lacks_bool_expr(ctx.dialect) {
          match (lhs.kind, rhs.kind) {
            (Literal(Bool(a)), Literal(Bool(b))) =>
              return render_literal(Bool(a != b), span, ctx)
            (Literal(Bool(b)), _) if expr_is_known_boolean(rhs, ctx.bindings, []) =>
              return if b {
                render_unary(Not, rhs, span, ctx)
              } else {
                render_expr(rhs, ctx)
              }
            (_, Literal(Bool(b))) if expr_is_known_boolean(lhs, ctx.bindings, []) =>
              return if b {
                render_unary(Not, lhs, span, ctx)
              } else {
                render_expr(lhs, ctx)
              }
            _ => ()
          }
        }
        let base_ctx = match
          enter_pred_as_scalar_ctx([lhs, rhs], false, span, ctx) {
          Ok(c) => c
          Err(e) => return Err(e)
        }
        match
          render_infix(
            " <> ",
            PREC_CMP,
            true,
            false,
            lhs,
            rhs,
            span,
            with_scalar_ctx(base_ctx),
          ) {
          Ok(r) => finish_predicate_expr(r, false, span, ctx)
          Err(e) => Err(e)
        }
      }
    Coalesce => {
      let items : Array[@rq.Expr] = []
      collect_coalesce_args(lhs, items)
      collect_coalesce_args(rhs, items)
      match render_sql_func("COALESCE", items, span, scalar_ctx) {
        Ok(r) => finish_scalar_expr(r, span, ctx)
        Err(e) => Err(e)
      }
    }
    Or => {
      let base_ctx = match
        enter_pred_as_scalar_ctx([lhs, rhs], false, span, ctx) {
        Ok(c) => c
        Err(e) => return Err(e)
      }
      let _ = pred_ctx
      match
        render_infix(
          " OR ",
          PREC_OR,
          false,
          false,
          lhs,
          rhs,
          span,
          with_predicate_ctx(base_ctx),
        ) {
        Ok(r) => finish_predicate_expr(r, false, span, ctx)
        Err(e) => Err(e)
      }
    }
    And => {
      let base_ctx = match
        enter_pred_as_scalar_ctx([lhs, rhs], false, span, ctx) {
        Ok(c) => c
        Err(e) => return Err(e)
      }
      match
        render_infix(
          " AND ",
          PREC_AND,
          false,
          false,
          lhs,
          rhs,
          span,
          with_predicate_ctx(base_ctx),
        ) {
        Ok(r) => finish_predicate_expr(r, false, span, ctx)
        Err(e) => Err(e)
      }
    }
    Lt => {
      let base_ctx = match
        enter_pred_as_scalar_ctx([lhs, rhs], false, span, ctx) {
        Ok(c) => c
        Err(e) => return Err(e)
      }
      match
        render_infix(
          " < ",
          PREC_CMP,
          true,
          false,
          lhs,
          rhs,
          span,
          with_scalar_ctx(base_ctx),
        ) {
        Ok(r) => finish_predicate_expr(r, false, span, ctx)
        Err(e) => Err(e)
      }
    }
    Lte => {
      let base_ctx = match
        enter_pred_as_scalar_ctx([lhs, rhs], false, span, ctx) {
        Ok(c) => c
        Err(e) => return Err(e)
      }
      match
        render_infix(
          " <= ",
          PREC_CMP,
          true,
          false,
          lhs,
          rhs,
          span,
          with_scalar_ctx(base_ctx),
        ) {
        Ok(r) => finish_predicate_expr(r, false, span, ctx)
        Err(e) => Err(e)
      }
    }
    Gt => {
      let base_ctx = match
        enter_pred_as_scalar_ctx([lhs, rhs], false, span, ctx) {
        Ok(c) => c
        Err(e) => return Err(e)
      }
      match
        render_infix(
          " > ",
          PREC_CMP,
          true,
          false,
          lhs,
          rhs,
          span,
          with_scalar_ctx(base_ctx),
        ) {
        Ok(r) => finish_predicate_expr(r, false, span, ctx)
        Err(e) => Err(e)
      }
    }
    Gte => {
      let base_ctx = match
        enter_pred_as_scalar_ctx([lhs, rhs], false, span, ctx) {
        Ok(c) => c
        Err(e) => return Err(e)
      }
      match
        render_infix(
          " >= ",
          PREC_CMP,
          true,
          false,
          lhs,
          rhs,
          span,
          with_scalar_ctx(base_ctx),
        ) {
        Ok(r) => finish_predicate_expr(r, false, span, ctx)
        Err(e) => Err(e)
      }
    }
    Add => {
      if ctx.dialect == Mysql || ctx.dialect == Mssql {
        let l_iv = resolve_mysql_interval_literal(lhs, ctx.bindings, [])
        let r_iv = resolve_mysql_interval_literal(rhs, ctx.bindings, [])
        match (l_iv, r_iv) {
          (None, Some((val, unit, iv_span))) => {
            let l = match render_expr(lhs, scalar_ctx) {
              Ok(v) => v
              Err(e) => return Err(e)
            }
            if ctx.dialect == Mssql {
              return render_mssql_dateadd(
                l.sql,
                val,
                unit,
                false,
                iv_span,
                span,
                ctx,
              )
            }
            let iv_sql = match
              render_interval_literal(val, unit, Mysql, iv_span) {
              Ok(s) => s
              Err(e) => return Err(e)
            }
            if ctx.validate_only {
              return Ok(atom_expr("0"))
            }
            let sql = "DATE_ADD(" + l.sql + ", " + iv_sql + ")"
            return match
              ctx.budget.charge_bytes(utf8_byte_len(iv_sql) + 14, span) {
              Ok(_) => Ok(atom_expr(sql))
              Err(e) => Err(e)
            }
          }
          (Some((val, unit, iv_span)), None) => {
            if ctx.dialect == Mssql {
              let r = match render_expr(rhs, scalar_ctx) {
                Ok(v) => v
                Err(e) => return Err(e)
              }
              return render_mssql_dateadd(
                r.sql,
                val,
                unit,
                false,
                iv_span,
                span,
                ctx,
              )
            }
            let iv_sql = match
              render_interval_literal(val, unit, Mysql, iv_span) {
              Ok(s) => s
              Err(e) => return Err(e)
            }
            let r = match render_expr(rhs, scalar_ctx) {
              Ok(v) => v
              Err(e) => return Err(e)
            }
            if ctx.validate_only {
              return Ok(atom_expr("0"))
            }
            let sql = "DATE_ADD(" + r.sql + ", " + iv_sql + ")"
            return match
              ctx.budget.charge_bytes(utf8_byte_len(iv_sql) + 14, span) {
              Ok(_) => Ok(atom_expr(sql))
              Err(e) => Err(e)
            }
          }
          _ => ()
        }
      }
      match
        render_infix(" + ", PREC_ADD, false, false, lhs, rhs, span, scalar_ctx) {
        Ok(r) => finish_scalar_expr(r, span, ctx)
        Err(e) => Err(e)
      }
    }
    Sub => {
      if ctx.dialect == Mysql || ctx.dialect == Mssql {
        let l_iv = resolve_mysql_interval_literal(lhs, ctx.bindings, [])
        let r_iv = resolve_mysql_interval_literal(rhs, ctx.bindings, [])
        match (l_iv, r_iv) {
          (None, Some((val, unit, iv_span))) => {
            let l = match render_expr(lhs, scalar_ctx) {
              Ok(v) => v
              Err(e) => return Err(e)
            }
            if ctx.dialect == Mssql {
              return render_mssql_dateadd(
                l.sql,
                val,
                unit,
                true,
                iv_span,
                span,
                ctx,
              )
            }
            let iv_sql = match
              render_interval_literal(val, unit, Mysql, iv_span) {
              Ok(s) => s
              Err(e) => return Err(e)
            }
            if ctx.validate_only {
              return Ok(atom_expr("0"))
            }
            let sql = "DATE_SUB(" + l.sql + ", " + iv_sql + ")"
            return match
              ctx.budget.charge_bytes(utf8_byte_len(iv_sql) + 14, span) {
              Ok(_) => Ok(atom_expr(sql))
              Err(e) => Err(e)
            }
          }
          _ => ()
        }
      }
      match
        render_infix(" - ", PREC_ADD, false, true, lhs, rhs, span, scalar_ctx) {
        Ok(r) => finish_scalar_expr(r, span, ctx)
        Err(e) => Err(e)
      }
    }
    Mul =>
      match
        render_infix(" * ", PREC_MUL, false, true, lhs, rhs, span, scalar_ctx) {
        Ok(r) => finish_scalar_expr(r, span, ctx)
        Err(e) => Err(e)
      }
    Mod =>
      match ctx.dialect {
        Bigquery | Oracle | Ansi =>
          match render_sql_func("MOD", [lhs, rhs], span, scalar_ctx) {
            Ok(r) => finish_scalar_expr(r, span, ctx)
            Err(e) => Err(e)
          }
        _ =>
          match
            render_infix(
              " % ",
              PREC_MUL,
              false,
              true,
              lhs,
              rhs,
              span,
              scalar_ctx,
            ) {
            Ok(r) => finish_scalar_expr(r, span, ctx)
            Err(e) => Err(e)
          }
      }
    DivFloat =>
      match ctx.dialect {
        Sqlite | Postgres | Ansi | Mssql | Redshift | Glaredb => {
          let l = match render_expr(lhs, scalar_ctx) {
            Ok(v) => v
            Err(e) => return Err(e)
          }
          let r = match render_expr(rhs, scalar_ctx) {
            Ok(v) => v
            Err(e) => return Err(e)
          }
          if ctx.validate_only {
            return Ok(atom_expr("0"))
          }
          let r_sql = if r.prec <= PREC_MUL { "(" + r.sql + ")" } else { r.sql }
          let cast_ty = match ctx.dialect {
            Sqlite => "REAL"
            Mssql => "FLOAT"
            _ => "DOUBLE PRECISION"
          }
          let sql = "CAST(" + l.sql + " AS " + cast_ty + ") / " + r_sql
          match ctx.budget.charge_bytes(30, span) {
            Ok(_) =>
              finish_scalar_expr(
                {
                  sql,
                  prec: PREC_MUL,
                  starts_with_minus: false,
                  starts_with_plus: false,
                },
                span,
                ctx,
              )
            Err(e) => Err(e)
          }
        }
        Generic | Mysql | Duckdb | Clickhouse | Bigquery | Snowflake | Oracle =>
          match
            render_infix(
              " / ",
              PREC_MUL,
              false,
              true,
              lhs,
              rhs,
              span,
              scalar_ctx,
            ) {
            Ok(r) => finish_scalar_expr(r, span, ctx)
            Err(e) => Err(e)
          }
      }
    DivInt =>
      match ctx.dialect {
        Mysql =>
          render_infix(
            " DIV ",
            PREC_MUL,
            false,
            true,
            lhs,
            rhs,
            span,
            scalar_ctx,
          )
        Duckdb =>
          if expr_is_statically_float(lhs, ctx.bindings, ctx.known_float_cids, []) ||
            expr_is_statically_float(rhs, ctx.bindings, ctx.known_float_cids, []) {
            let l = match render_expr(lhs, scalar_ctx) {
              Ok(v) => v
              Err(e) => return Err(e)
            }
            let r = match render_expr(rhs, scalar_ctx) {
              Ok(v) => v
              Err(e) => return Err(e)
            }
            if ctx.validate_only {
              return Ok(atom_expr("0"))
            }
            let l_sql = if l.prec < PREC_MUL {
              "(" + l.sql + ")"
            } else {
              l.sql
            }
            let r_sql = if r.prec <= PREC_MUL {
              "(" + r.sql + ")"
            } else {
              r.sql
            }
            let sql = "CAST(TRUNC(" + l_sql + " / " + r_sql + ") AS BIGINT)"
            match ctx.budget.charge_bytes(32, span) {
              Ok(_) => Ok(atom_expr(sql))
              Err(e) => Err(e)
            }
          } else {
            render_infix(
              " // ",
              PREC_MUL,
              false,
              true,
              lhs,
              rhs,
              span,
              scalar_ctx,
            )
          }
        Clickhouse => render_sql_func("intDiv", [lhs, rhs], span, scalar_ctx)
        Postgres => {
          let l = match render_expr(lhs, scalar_ctx) {
            Ok(v) => v
            Err(e) => return Err(e)
          }
          let r = match render_expr(rhs, scalar_ctx) {
            Ok(v) => v
            Err(e) => return Err(e)
          }
          if ctx.validate_only {
            return Ok(atom_expr("0"))
          }
          let sql = "CAST(DIV(CAST(" +
            l.sql +
            " AS NUMERIC), CAST(" +
            r.sql +
            " AS NUMERIC)) AS BIGINT)"
          match ctx.budget.charge_bytes(54, span) {
            Ok(_) => Ok(atom_expr(sql))
            Err(e) => Err(e)
          }
        }
        Bigquery =>
          if expr_is_statically_float(lhs, ctx.bindings, ctx.known_float_cids, []) ||
            expr_is_statically_float(rhs, ctx.bindings, ctx.known_float_cids, []) {
            let l = match render_expr(lhs, scalar_ctx) {
              Ok(v) => v
              Err(e) => return Err(e)
            }
            let r = match render_expr(rhs, scalar_ctx) {
              Ok(v) => v
              Err(e) => return Err(e)
            }
            if ctx.validate_only {
              return Ok(atom_expr("0"))
            }
            let l_sql = if l.prec < PREC_MUL {
              "(" + l.sql + ")"
            } else {
              l.sql
            }
            let r_sql = if r.prec <= PREC_MUL {
              "(" + r.sql + ")"
            } else {
              r.sql
            }
            let sql = "CAST(TRUNC(" + l_sql + " / " + r_sql + ") AS INT64)"
            match ctx.budget.charge_bytes(32, span) {
              Ok(_) => Ok(atom_expr(sql))
              Err(e) => Err(e)
            }
          } else {
            render_sql_func("DIV", [lhs, rhs], span, scalar_ctx)
          }
        Ansi => {
          // Exact integer path avoids IEEE-754 `DOUBLE PRECISION` precision loss on >2^53 integers:
          // in ISO ANSI SQL `MOD(a, b)` keeps `a`'s sign, so `a - MOD(a, b)` is an exact multiple of `b`
          // moving toward zero (never overflows `INT64_MIN`/`INT64_MAX`). Float operands use `CEIL`/`FLOOR`.
          // Both paths expand `lhs` and `rhs` multiple times, so reject opaque `SString` operands up front.
          match reject_duplicated_opaque_sstring([lhs, rhs], "//", span, ctx) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
          let ansi_is_float = expr_is_statically_float(
              lhs,
              ctx.bindings,
              ctx.known_float_cids,
              [],
            ) ||
            expr_is_statically_float(rhs, ctx.bindings, ctx.known_float_cids, [])
          let l = match render_expr(lhs, scalar_ctx) {
            Ok(v) => v
            Err(e) => return Err(e)
          }
          let r = match render_expr(rhs, scalar_ctx) {
            Ok(v) => v
            Err(e) => return Err(e)
          }
          if ctx.validate_only {
            return Ok(atom_expr("0"))
          }
          let r_sql = if r.prec <= PREC_MUL ||
            r.starts_with_minus ||
            r.starts_with_plus {
            "(" + r.sql + ")"
          } else {
            r.sql
          }
          if ansi_is_float {
            let q_expr = "CAST(" + l.sql + " AS DOUBLE PRECISION) / " + r_sql
            let sql = "CAST(CASE WHEN " +
              q_expr +
              " < 0 THEN CEIL(" +
              q_expr +
              ") ELSE FLOOR(" +
              q_expr +
              ") END AS BIGINT)"
            match
              ctx.budget.charge_bytes(76 + utf8_byte_len(q_expr) * 2, span) {
              Ok(_) => Ok(atom_expr(sql))
              Err(e) => Err(e)
            }
          } else {
            let l_sub = if l.prec < PREC_ADD {
              "(" + l.sql + ")"
            } else {
              l.sql
            }
            let sql = "CAST((" +
              l_sub +
              " - MOD(" +
              l.sql +
              ", " +
              r.sql +
              ")) / " +
              r_sql +
              " AS BIGINT)"
            match
              ctx.budget.charge_bytes(
                32 + utf8_byte_len(l.sql) + utf8_byte_len(r.sql),
                span,
              ) {
              Ok(_) => Ok(atom_expr(sql))
              Err(e) => Err(e)
            }
          }
        }
        Oracle => {
          let l = match render_expr(lhs, scalar_ctx) {
            Ok(v) => v
            Err(e) => return Err(e)
          }
          let r = match render_expr(rhs, scalar_ctx) {
            Ok(v) => v
            Err(e) => return Err(e)
          }
          if ctx.validate_only {
            return Ok(atom_expr("0"))
          }
          let l_sql = if l.prec < PREC_MUL { "(" + l.sql + ")" } else { l.sql }
          let r_sql = if r.prec <= PREC_MUL { "(" + r.sql + ")" } else { r.sql }
          let sql = "TRUNC(" + l_sql + " / " + r_sql + ")"
          match ctx.budget.charge_bytes(16, span) {
            Ok(_) => finish_scalar_expr(atom_expr(sql), span, ctx)
            Err(e) => Err(e)
          }
        }
        Snowflake | Redshift | Glaredb => {
          let l = match render_expr(lhs, scalar_ctx) {
            Ok(v) => v
            Err(e) => return Err(e)
          }
          let r = match render_expr(rhs, scalar_ctx) {
            Ok(v) => v
            Err(e) => return Err(e)
          }
          if ctx.validate_only {
            return Ok(atom_expr("0"))
          }
          let l_sql = if l.prec < PREC_MUL { "(" + l.sql + ")" } else { l.sql }
          let r_sql = if r.prec <= PREC_MUL { "(" + r.sql + ")" } else { r.sql }
          let sql = "CAST(TRUNC(" + l_sql + " / " + r_sql + ") AS BIGINT)"
          match ctx.budget.charge_bytes(32, span) {
            Ok(_) => Ok(atom_expr(sql))
            Err(e) => Err(e)
          }
        }
        Mssql => {
          // SQL Server `CAST(... AS BIGINT)` truncates both integer and float/decimal quotients toward zero.
          let l = match render_expr(lhs, scalar_ctx) {
            Ok(v) => v
            Err(e) => return Err(e)
          }
          let r = match render_expr(rhs, scalar_ctx) {
            Ok(v) => v
            Err(e) => return Err(e)
          }
          if ctx.validate_only {
            return Ok(atom_expr("0"))
          }
          let l_sql = if l.prec < PREC_MUL { "(" + l.sql + ")" } else { l.sql }
          let r_sql = if r.prec <= PREC_MUL { "(" + r.sql + ")" } else { r.sql }
          let sql = "CAST(" + l_sql + " / " + r_sql + " AS BIGINT)"
          match ctx.budget.charge_bytes(24, span) {
            Ok(_) => finish_scalar_expr(atom_expr(sql), span, ctx)
            Err(e) => Err(e)
          }
        }
        Generic | Sqlite => {
          let l = match render_expr(lhs, scalar_ctx) {
            Ok(v) => v
            Err(e) => return Err(e)
          }
          let r = match render_expr(rhs, scalar_ctx) {
            Ok(v) => v
            Err(e) => return Err(e)
          }
          if ctx.validate_only {
            return Ok(atom_expr("0"))
          }
          let l_sql = if l.prec < PREC_MUL { "(" + l.sql + ")" } else { l.sql }
          let r_sql = if r.prec <= PREC_MUL { "(" + r.sql + ")" } else { r.sql }
          let target_ty = match ctx.dialect {
            Generic => "INT"
            _ => "INTEGER"
          }
          let sql = "CAST(" + l_sql + " / " + r_sql + " AS " + target_ty + ")"
          match ctx.budget.charge_bytes(20, span) {
            Ok(_) => Ok(atom_expr(sql))
            Err(e) => Err(e)
          }
        }
      }
    Pow =>
      match ctx.dialect {
        Sqlite if ctx.policy.sqlite_profile == Minimal =>
          Err(
            SqlError::new(
              UnsupportedFeature,
              "power operator `**` is not supported in `sql.sqlite` under `SqliteProfile::Minimal`",
              span,
              hint="use `SqliteProfile::MathExtensions` (default) for SQLite builds with SQLITE_ENABLE_MATH_FUNCTIONS, or rewrite small integer powers via multiplication",
            ),
          )
        _ =>
          match render_sql_func("POWER", [lhs, rhs], span, scalar_ctx) {
            Ok(r) => finish_scalar_expr(r, span, ctx)
            Err(e) => Err(e)
          }
      }
    RegexSearch => render_regex(lhs, rhs, span, ctx)
    In => render_in(lhs, rhs, span, ctx)
  }
}

///|
/// Render a binary infix operator with exact precedence and `--` double-minus protection.
fn render_infix(
  op_str : String,
  prec : Int32,
  wrap_eq_left : Bool,
  non_assoc_right : Bool,
  lhs : @rq.Expr,
  rhs : @rq.Expr,
  span : @syntax.Span,
  ctx : ExprRenderCtx,
) -> Result[RenderedExpr, SqlError] {
  let l = match render_expr(lhs, ctx) {
    Ok(v) => v
    Err(e) => return Err(e)
  }
  let r = match render_expr(rhs, ctx) {
    Ok(v) => v
    Err(e) => return Err(e)
  }
  if ctx.validate_only {
    return Ok(atom_expr("0"))
  }
  let wrap_l = if wrap_eq_left { l.prec <= prec } else { l.prec < prec }
  let wrap_r = if wrap_eq_left || non_assoc_right {
    r.prec <= prec || (op_str == " - " && r.starts_with_minus)
  } else {
    r.prec < prec
  }
  let l_sql = if wrap_l { "(" + l.sql + ")" } else { l.sql }
  let r_sql = if wrap_r { "(" + r.sql + ")" } else { r.sql }
  match ctx.budget.charge_bytes(utf8_byte_len(op_str) + 4, span) {
    Ok(_) =>
      Ok({
        sql: l_sql + op_str + r_sql,
        prec,
        starts_with_minus: !wrap_l && l.starts_with_minus,
        starts_with_plus: !wrap_l && l.starts_with_plus,
      })
    Err(e) => Err(e)
  }
}

///|
fn render_sql_func(
  sql_name : String,
  args : Array[@rq.Expr],
  span : @syntax.Span,
  ctx : ExprRenderCtx,
) -> Result[RenderedExpr, SqlError] {
  let arg_ctx = with_scalar_ctx(ctx)
  if ctx.validate_only {
    for arg in args {
      match render_expr(arg, arg_ctx) {
        Ok(_) => ()
        Err(e) => return Err(e)
      }
    }
    return Ok(atom_expr("0"))
  }
  let sb = StringBuilder()
  sb.write_string(sql_name)
  sb.write_char('(')
  for i in 0..<args.length() {
    if i > 0 {
      sb.write_string(", ")
    }
    let r = match render_expr(args[i], arg_ctx) {
      Ok(v) => v
      Err(e) => return Err(e)
    }
    sb.write_string(r.sql)
  }
  sb.write_char(')')
  match
    ctx.budget.charge_bytes(
      utf8_byte_len(sql_name) + 2 + args.length() * 2,
      span,
    ) {
    Ok(_) => Ok(atom_expr(sb.to_string()))
    Err(e) => Err(e)
  }
}

///|
fn render_regex(
  text_expr : @rq.Expr,
  pat_expr : @rq.Expr,
  span : @syntax.Span,
  ctx : ExprRenderCtx,
) -> Result[RenderedExpr, SqlError] {
  let scalar_ctx = with_scalar_ctx(ctx)
  match ctx.dialect {
    Sqlite =>
      if ctx.policy.sqlite_profile != MathAndRegexp {
        Err(
          SqlError::new(
            UnsupportedFeature,
            "regex match (`~=` / `std.regex`) is not supported in `sql.sqlite` unless `SqliteProfile::MathAndRegexp` is enabled (standard SQLite builds do not register `REGEXP`)",
            span,
            hint="use `SqliteProfile::MathAndRegexp` if your SQLite host registers a `REGEXP` function, or use `std.text.contains` / `starts_with` / `ends_with`",
          ),
        )
      } else {
        let t = match render_expr(text_expr, scalar_ctx) {
          Ok(v) => v
          Err(e) => return Err(e)
        }
        let p = match render_expr(pat_expr, scalar_ctx) {
          Ok(v) => v
          Err(e) => return Err(e)
        }
        if ctx.validate_only {
          return Ok(atom_expr("0"))
        }
        let t_sql = if t.prec <= PREC_CMP { "(" + t.sql + ")" } else { t.sql }
        let p_sql = if p.prec <= PREC_CMP { "(" + p.sql + ")" } else { p.sql }
        match ctx.budget.charge_bytes(12, span) {
          Ok(_) =>
            Ok({
              sql: t_sql + " REGEXP " + p_sql,
              prec: PREC_CMP,
              starts_with_minus: false,
              starts_with_plus: false,
            })
          Err(e) => Err(e)
        }
      }
    Mssql =>
      Err(
        SqlError::new(
          UnsupportedFeature,
          "regex match (`~=` / `std.regex`) is not supported in `sql.mssql` (SQL Server has no built-in regex operator)",
          span,
          hint="use `std.text.contains` / `starts_with` / `ends_with`",
        ),
      )
    Generic | Postgres | Redshift | Glaredb =>
      render_infix(
        " ~ ",
        PREC_CMP,
        true,
        false,
        text_expr,
        pat_expr,
        span,
        scalar_ctx,
      )
    Ansi => render_sql_func("REGEXP", [text_expr, pat_expr], span, scalar_ctx)
    Mysql =>
      render_sql_func("REGEXP_LIKE", [text_expr, pat_expr], span, scalar_ctx)
    Oracle => {
      let base_ctx = match
        enter_pred_as_scalar_ctx([text_expr, pat_expr], false, span, ctx) {
        Ok(c) => c
        Err(e) => return Err(e)
      }
      match
        render_sql_func(
          "REGEXP_LIKE",
          [text_expr, pat_expr],
          span,
          with_scalar_ctx(base_ctx),
        ) {
        Ok(r) => finish_predicate_expr(r, false, span, ctx)
        Err(e) => Err(e)
      }
    }
    Snowflake => {
      // Snowflake `REGEXP_LIKE` anchors both ends; use `REGEXP_INSTR > 0` for unanchored search
      // and guard empty pattern (where Snowflake returns 0) + NULL propagation.
      // Dynamic (non-literal) patterns expand `text_expr` (2x) and `pat_expr` (3x); reject opaque `SString`.
      let is_lit_pat = pat_expr.kind is Literal(String(_)) ||
        pat_expr.kind is Literal(RawString(_))
      if !is_lit_pat {
        match
          reject_duplicated_opaque_sstring(
            [text_expr, pat_expr],
            "std.regex",
            span,
            ctx,
          ) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
      }
      let t_r = match render_expr(text_expr, scalar_ctx) {
        Ok(v) => v
        Err(e) => return Err(e)
      }
      let p_r = match render_expr(pat_expr, scalar_ctx) {
        Ok(v) => v
        Err(e) => return Err(e)
      }
      if ctx.validate_only {
        return Ok(atom_expr("0"))
      }
      match pat_expr.kind {
        Literal(String("")) | Literal(RawString("")) => {
          let t_sql = if t_r.prec <= PREC_CMP {
            "(" + t_r.sql + ")"
          } else {
            t_r.sql
          }
          let sql = "CASE WHEN " +
            t_sql +
            " IS NOT NULL THEN TRUE ELSE NULL END"
          match ctx.budget.charge_bytes(42, span) {
            Ok(_) => Ok(atom_expr(sql))
            Err(e) => Err(e)
          }
        }
        Literal(String(_)) | Literal(RawString(_)) => {
          let sql = "REGEXP_INSTR(" + t_r.sql + ", " + p_r.sql + ") > 0"
          match ctx.budget.charge_bytes(22, span) {
            Ok(_) =>
              Ok({
                sql,
                prec: PREC_CMP,
                starts_with_minus: false,
                starts_with_plus: false,
              })
            Err(e) => Err(e)
          }
        }
        _ => {
          let t_sql = if t_r.prec <= PREC_CMP {
            "(" + t_r.sql + ")"
          } else {
            t_r.sql
          }
          let p_sql = if p_r.prec <= PREC_CMP {
            "(" + p_r.sql + ")"
          } else {
            p_r.sql
          }
          let sql = "CASE WHEN " +
            t_sql +
            " IS NULL OR " +
            p_sql +
            " IS NULL THEN NULL WHEN " +
            p_sql +
            " = '' THEN TRUE ELSE REGEXP_INSTR(" +
            t_r.sql +
            ", " +
            p_r.sql +
            ") > 0 END"
          match
            ctx.budget.charge_bytes(
              92 + utf8_byte_len(t_r.sql) + utf8_byte_len(p_r.sql) * 2,
              span,
            ) {
            Ok(_) => Ok(atom_expr(sql))
            Err(e) => Err(e)
          }
        }
      }
    }
    Duckdb =>
      render_sql_func("REGEXP_MATCHES", [text_expr, pat_expr], span, scalar_ctx)
    Clickhouse =>
      render_sql_func("match", [text_expr, pat_expr], span, scalar_ctx)
    Bigquery =>
      render_sql_func(
        "REGEXP_CONTAINS",
        [text_expr, pat_expr],
        span,
        scalar_ctx,
      )
  }
}

///|
fn render_in(
  val_expr : @rq.Expr,
  container_expr : @rq.Expr,
  span : @syntax.Span,
  ctx : ExprRenderCtx,
) -> Result[RenderedExpr, SqlError] {
  let base_ctx = match
    enter_pred_as_scalar_ctx([val_expr, container_expr], false, span, ctx) {
    Ok(c) => c
    Err(e) => return Err(e)
  }
  let scalar_ctx = with_scalar_ctx(base_ctx)
  let val = match render_expr(val_expr, scalar_ctx) {
    Ok(v) => v
    Err(e) => return Err(e)
  }
  let val_sql = if val.prec <= PREC_CMP { "(" + val.sql + ")" } else { val.sql }
  let val_neg = val.prec > PREC_CMP && val.starts_with_minus
  let val_pos = val.prec > PREC_CMP && val.starts_with_plus
  match container_expr.kind {
    Range(Some(lo), Some(hi)) => {
      let lo_r = match render_expr(lo, scalar_ctx) {
        Ok(v) => v
        Err(e) => return Err(e)
      }
      let hi_r = match render_expr(hi, scalar_ctx) {
        Ok(v) => v
        Err(e) => return Err(e)
      }
      if ctx.validate_only {
        return Ok(atom_expr("0"))
      }
      let lo_sql = if lo_r.prec <= PREC_CMP {
        "(" + lo_r.sql + ")"
      } else {
        lo_r.sql
      }
      let hi_sql = if hi_r.prec <= PREC_CMP {
        "(" + hi_r.sql + ")"
      } else {
        hi_r.sql
      }
      let sql = val_sql + " BETWEEN " + lo_sql + " AND " + hi_sql
      match ctx.budget.charge_bytes(16, span) {
        Ok(_) =>
          finish_predicate_expr(
            {
              sql,
              prec: PREC_CMP,
              starts_with_minus: val_neg,
              starts_with_plus: val_pos,
            },
            false,
            span,
            ctx,
          )
        Err(e) => Err(e)
      }
    }
    Range(Some(lo), None) => {
      let lo_r = match render_expr(lo, scalar_ctx) {
        Ok(v) => v
        Err(e) => return Err(e)
      }
      if ctx.validate_only {
        return Ok(atom_expr("0"))
      }
      let lo_sql = if lo_r.prec <= PREC_CMP {
        "(" + lo_r.sql + ")"
      } else {
        lo_r.sql
      }
      match ctx.budget.charge_bytes(6, span) {
        Ok(_) =>
          finish_predicate_expr(
            {
              sql: val_sql + " >= " + lo_sql,
              prec: PREC_CMP,
              starts_with_minus: val_neg,
              starts_with_plus: val_pos,
            },
            false,
            span,
            ctx,
          )
        Err(e) => Err(e)
      }
    }
    Range(None, Some(hi)) => {
      let hi_r = match render_expr(hi, scalar_ctx) {
        Ok(v) => v
        Err(e) => return Err(e)
      }
      if ctx.validate_only {
        return Ok(atom_expr("0"))
      }
      let hi_sql = if hi_r.prec <= PREC_CMP {
        "(" + hi_r.sql + ")"
      } else {
        hi_r.sql
      }
      match ctx.budget.charge_bytes(6, span) {
        Ok(_) =>
          finish_predicate_expr(
            {
              sql: val_sql + " <= " + hi_sql,
              prec: PREC_CMP,
              starts_with_minus: val_neg,
              starts_with_plus: val_pos,
            },
            false,
            span,
            ctx,
          )
        Err(e) => Err(e)
      }
    }
    Range(None, None) =>
      Err(
        SqlError::new(
          InvalidIr,
          "unbounded range `..` is not valid in `std.in`",
          container_expr.span,
        ),
      )
    Array(items) => {
      if items.is_empty() {
        return Err(
          SqlError::new(
            InvalidIr,
            "empty array `[]` is not valid in `std.in`",
            container_expr.span,
          ),
        )
      }
      if ctx.validate_only {
        for item in items {
          match render_expr(item, scalar_ctx) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
        }
        return Ok(atom_expr("0"))
      }
      let sb = StringBuilder()
      sb.write_string(val_sql)
      sb.write_string(" IN (")
      for i in 0..<items.length() {
        if i > 0 {
          sb.write_string(", ")
        }
        let item_r = match render_expr(items[i], scalar_ctx) {
          Ok(v) => v
          Err(e) => return Err(e)
        }
        sb.write_string(item_r.sql)
      }
      sb.write_char(')')
      match ctx.budget.charge_bytes(8 + items.length() * 2, span) {
        Ok(_) =>
          finish_predicate_expr(
            {
              sql: sb.to_string(),
              prec: PREC_CMP,
              starts_with_minus: val_neg,
              starts_with_plus: val_pos,
            },
            false,
            span,
            ctx,
          )
        Err(e) => Err(e)
      }
    }
    Param(_) =>
      Err(
        SqlError::new(
          UnsupportedFeature,
          "parameter container `$param` in `std.in` is not supported in SQL codegen",
          container_expr.span,
          hint="use an explicit array `[...]` or range `lo..hi`",
        ),
      )
    _ =>
      Err(
        SqlError::new(
          UnsupportedExpression,
          "unsupported container expression in `std.in`",
          container_expr.span,
        ),
      )
  }
}

///|
/// Join already-rendered SQL expression pieces for `f"..."` / `std.concat`.
/// `sql.sqlite`, `sql.oracle`, and `sql.redshift` use ` || ` (Oracle & Redshift `CONCAT`
/// only take 2 arguments); all other dialects use `CONCAT(...)`.
fn join_concat_pieces(
  pieces : Array[RenderedExpr],
  span : @syntax.Span,
  ctx : ExprRenderCtx,
) -> Result[RenderedExpr, SqlError] {
  if ctx.validate_only {
    return Ok(atom_expr("0"))
  }
  if pieces.is_empty() {
    let empty_lit = if ctx.dialect == Mssql { "N''" } else { "''" }
    match ctx.budget.charge_bytes(utf8_byte_len(empty_lit), span) {
      Ok(_) => return finish_scalar_expr(atom_expr(empty_lit), span, ctx)
      Err(e) => return Err(e)
    }
  }
  if pieces.length() == 1 {
    return finish_scalar_expr(pieces[0], span, ctx)
  }
  let use_pipes = match ctx.dialect {
    Sqlite | Oracle | Redshift => true
    _ => false
  }
  if !use_pipes {
    let sb = StringBuilder()
    sb.write_string("CONCAT(")
    for i in 0..<pieces.length() {
      if i > 0 {
        sb.write_string(", ")
      }
      sb.write_string(pieces[i].sql)
    }
    sb.write_char(')')
    return match ctx.budget.charge_bytes(10 + pieces.length() * 2, span) {
      Ok(_) => finish_scalar_expr(atom_expr(sb.to_string()), span, ctx)
      Err(e) => Err(e)
    }
  }
  let sb = StringBuilder()
  for i in 0..<pieces.length() {
    if i > 0 {
      sb.write_string(" || ")
    }
    let p = pieces[i]
    if p.prec < PREC_ATOM {
      sb.write_char('(')
      sb.write_string(p.sql)
      sb.write_char(')')
    } else {
      sb.write_string(p.sql)
    }
  }
  match ctx.budget.charge_bytes(pieces.length() * 6, span) {
    Ok(_) =>
      finish_scalar_expr(
        {
          sql: sb.to_string(),
          prec: PREC_CONCAT,
          starts_with_minus: false,
          starts_with_plus: false,
        },
        span,
        ctx,
      )
    Err(e) => Err(e)
  }
}

///|
fn render_builtin_call(
  name : String,
  args : Array[@rq.Expr],
  span : @syntax.Span,
  ctx : ExprRenderCtx,
) -> Result[RenderedExpr, SqlError] {
  let scalar_ctx = with_scalar_ctx(ctx)
  match name {
    "std.coalesce" =>
      if args.is_empty() {
        Err(
          SqlError::new(
            InvalidIr,
            "`std.coalesce` requires at least 1 argument",
            span,
          ),
        )
      } else {
        match render_sql_func("COALESCE", args, span, scalar_ctx) {
          Ok(r) => finish_scalar_expr(r, span, ctx)
          Err(e) => Err(e)
        }
      }
    "std.concat" => {
      if args.is_empty() {
        return Err(
          SqlError::new(
            InvalidIr,
            "`std.concat` requires at least 1 argument",
            span,
          ),
        )
      }
      let pieces : Array[RenderedExpr] = []
      for a in args {
        let r = match render_expr(a, scalar_ctx) {
          Ok(v) => v
          Err(e) => return Err(e)
        }
        pieces.push(r)
      }
      join_concat_pieces(pieces, span, ctx)
    }
    "std.in" =>
      match args {
        [val, container] => render_in(val, container, span, ctx)
        _ =>
          Err(
            SqlError::new(
              InvalidIr,
              "`std.in` expects 2 arguments `[value, container]`, got \{args.length()}",
              span,
            ),
          )
      }
    "std.text.lower" => expect_1_func("LOWER", name, args, span, ctx)
    "std.text.upper" => expect_1_func("UPPER", name, args, span, ctx)
    "std.text.trim" => expect_1_func("TRIM", name, args, span, ctx)
    "std.text.ltrim" => expect_1_func("LTRIM", name, args, span, ctx)
    "std.text.rtrim" => expect_1_func("RTRIM", name, args, span, ctx)
    "std.text.length" =>
      match ctx.dialect {
        Mssql =>
          match args {
            [a] => {
              let a_r = match render_expr(a, scalar_ctx) {
                Ok(v) => v
                Err(e) => return Err(e)
              }
              if ctx.validate_only {
                return Ok(atom_expr("0"))
              }
              // SQL Server `LEN()` strips trailing spaces; append sentinel `N'#'` and subtract 1.
              let sql = "LEN(CAST(" + a_r.sql + " AS NVARCHAR(MAX)) + N'#') - 1"
              match ctx.budget.charge_bytes(44, span) {
                Ok(_) =>
                  finish_scalar_expr(
                    {
                      sql,
                      prec: PREC_ADD,
                      starts_with_minus: false,
                      starts_with_plus: false,
                    },
                    span,
                    ctx,
                  )
                Err(e) => Err(e)
              }
            }
            _ =>
              Err(
                SqlError::new(
                  InvalidIr,
                  "`std.text.length` expects 1 argument, got \{args.length()}",
                  span,
                ),
              )
          }
        Mysql | Clickhouse =>
          expect_1_func("CHAR_LENGTH", name, args, span, ctx)
        _ => expect_1_func("LENGTH", name, args, span, ctx)
      }
    "std.text.replace" =>
      // RQ order: [pattern, replacement, column] -> SQL: REPLACE(column, pattern, replacement)
      match args {
        [pat, rep, col] =>
          match render_sql_func("REPLACE", [col, pat, rep], span, scalar_ctx) {
            Ok(r) => finish_scalar_expr(r, span, ctx)
            Err(e) => Err(e)
          }
        _ =>
          Err(
            SqlError::new(
              InvalidIr,
              "`std.text.replace` expects 3 arguments `[pattern, replacement, column]`, got \{args.length()}",
              span,
            ),
          )
      }
    "std.text.extract" =>
      // RQ order: [offset, length, column] -> SQL: SUBSTR/SUBSTRING(column, offset, length)
      match args {
        [offset, length, col] => {
          let fname = match ctx.dialect {
            Sqlite | Bigquery | Snowflake | Oracle => "SUBSTR"
            Clickhouse => "substringUTF8"
            Generic
            | Postgres
            | Mysql
            | Duckdb
            | Ansi
            | Mssql
            | Redshift
            | Glaredb => "SUBSTRING"
          }
          match
            render_sql_func(fname, [col, offset, length], span, scalar_ctx) {
            Ok(r) => finish_scalar_expr(r, span, ctx)
            Err(e) => Err(e)
          }
        }
        _ =>
          Err(
            SqlError::new(
              InvalidIr,
              "`std.text.extract` expects 3 arguments `[offset, length, column]`, got \{args.length()}",
              span,
            ),
          )
      }
    "std.text.contains" =>
      // RQ order: [substring, column]
      match args {
        [sub, col] => {
          let is_two_val = ctx.dialect == Mssql &&
            (
              sub.kind is Literal(String("")) ||
              sub.kind is Literal(RawString(""))
            )
          let base_ctx = match
            enter_pred_as_scalar_ctx([sub, col], is_two_val, span, ctx) {
            Ok(c) => c
            Err(e) => return Err(e)
          }
          if ctx.dialect == Mssql &&
            !(sub.kind is Literal(String(_)) ||
            sub.kind is Literal(RawString(_))) {
            match
              reject_duplicated_opaque_sstring(
                [sub, col],
                "std.text.contains",
                span,
                base_ctx,
              ) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
          }
          let sub_r = match render_expr(sub, with_scalar_ctx(base_ctx)) {
            Ok(v) => v
            Err(e) => return Err(e)
          }
          let col_r = match render_expr(col, with_scalar_ctx(base_ctx)) {
            Ok(v) => v
            Err(e) => return Err(e)
          }
          if ctx.validate_only {
            return Ok(atom_expr("0"))
          }
          match ctx.dialect {
            Snowflake => {
              let sql = "CONTAINS(" + col_r.sql + ", " + sub_r.sql + ")"
              match ctx.budget.charge_bytes(14, span) {
                Ok(_) => Ok(atom_expr(sql))
                Err(e) => Err(e)
              }
            }
            Mssql =>
              match sub.kind {
                Literal(String("")) | Literal(RawString("")) => {
                  let col_sql = if col_r.prec <= PREC_CMP {
                    "(" + col_r.sql + ")"
                  } else {
                    col_r.sql
                  }
                  let sql = col_sql + " IS NOT NULL"
                  match ctx.budget.charge_bytes(14, span) {
                    Ok(_) =>
                      finish_predicate_expr(
                        {
                          sql,
                          prec: PREC_CMP,
                          starts_with_minus: false,
                          starts_with_plus: false,
                        },
                        true,
                        span,
                        ctx,
                      )
                    Err(e) => Err(e)
                  }
                }
                Literal(String(_)) | Literal(RawString(_)) => {
                  let sql = "CHARINDEX(" +
                    sub_r.sql +
                    ", " +
                    col_r.sql +
                    ") > 0"
                  match ctx.budget.charge_bytes(20, span) {
                    Ok(_) =>
                      finish_predicate_expr(
                        {
                          sql,
                          prec: PREC_CMP,
                          starts_with_minus: false,
                          starts_with_plus: false,
                        },
                        false,
                        span,
                        ctx,
                      )
                    Err(e) => Err(e)
                  }
                }
                _ => {
                  // Guard empty needle (`CHARINDEX(N'', col) = 0` in T-SQL) without trailing-space collapse.
                  let col_sql = if col_r.prec <= PREC_CMP {
                    "(" + col_r.sql + ")"
                  } else {
                    col_r.sql
                  }
                  let sql = "(DATALENGTH(CAST(" +
                    sub_r.sql +
                    " AS NVARCHAR(MAX))) = 0 AND " +
                    col_sql +
                    " IS NOT NULL) OR CHARINDEX(" +
                    sub_r.sql +
                    ", " +
                    col_r.sql +
                    ") > 0"
                  match
                    ctx.budget.charge_bytes(
                      84 + utf8_byte_len(sub_r.sql) + utf8_byte_len(col_r.sql),
                      span,
                    ) {
                    Ok(_) =>
                      finish_predicate_expr(
                        {
                          sql,
                          prec: PREC_OR,
                          starts_with_minus: false,
                          starts_with_plus: false,
                        },
                        false,
                        span,
                        ctx,
                      )
                    Err(e) => Err(e)
                  }
                }
              }
            Sqlite | Oracle => {
              let sql = "INSTR(" + col_r.sql + ", " + sub_r.sql + ") > 0"
              match ctx.budget.charge_bytes(20, span) {
                Ok(_) =>
                  finish_predicate_expr(
                    {
                      sql,
                      prec: PREC_CMP,
                      starts_with_minus: false,
                      starts_with_plus: false,
                    },
                    false,
                    span,
                    ctx,
                  )
                Err(e) => Err(e)
              }
            }
            Clickhouse => {
              let sql = "position(" + col_r.sql + ", " + sub_r.sql + ") > 0"
              match ctx.budget.charge_bytes(20, span) {
                Ok(_) =>
                  Ok({
                    sql,
                    prec: PREC_CMP,
                    starts_with_minus: false,
                    starts_with_plus: false,
                  })
                Err(e) => Err(e)
              }
            }
            Bigquery => {
              let sql = "STRPOS(" + col_r.sql + ", " + sub_r.sql + ") > 0"
              match ctx.budget.charge_bytes(20, span) {
                Ok(_) =>
                  Ok({
                    sql,
                    prec: PREC_CMP,
                    starts_with_minus: false,
                    starts_with_plus: false,
                  })
                Err(e) => Err(e)
              }
            }
            Generic | Postgres | Mysql | Duckdb | Ansi | Redshift | Glaredb => {
              let sub_sql = if sub_r.prec <= PREC_CMP {
                "(" + sub_r.sql + ")"
              } else {
                sub_r.sql
              }
              let sql = "POSITION(" + sub_sql + " IN " + col_r.sql + ") > 0"
              match ctx.budget.charge_bytes(20, span) {
                Ok(_) =>
                  Ok({
                    sql,
                    prec: PREC_CMP,
                    starts_with_minus: false,
                    starts_with_plus: false,
                  })
                Err(e) => Err(e)
              }
            }
          }
        }
        _ =>
          Err(
            SqlError::new(
              InvalidIr,
              "`std.text.contains` expects 2 arguments `[substring, column]`, got \{args.length()}",
              span,
            ),
          )
      }
    "std.text.starts_with" =>
      // RQ order: [prefix, column] -> case-sensitive & LIKE-wildcard-safe
      match args {
        [prefix, col] => {
          let base_ctx = match
            enter_pred_as_scalar_ctx([prefix, col], false, span, ctx) {
            Ok(c) => c
            Err(e) => return Err(e)
          }
          match ctx.dialect {
            Ansi | Mssql | Oracle | Redshift =>
              match
                reject_duplicated_opaque_sstring(
                  [prefix],
                  "std.text.starts_with",
                  span,
                  base_ctx,
                ) {
                Ok(_) => ()
                Err(e) => return Err(e)
              }
            _ => ()
          }
          let p_r = match render_expr(prefix, with_scalar_ctx(base_ctx)) {
            Ok(v) => v
            Err(e) => return Err(e)
          }
          let c_r = match render_expr(col, with_scalar_ctx(base_ctx)) {
            Ok(v) => v
            Err(e) => return Err(e)
          }
          if ctx.validate_only {
            return Ok(atom_expr("0"))
          }
          match ctx.dialect {
            Sqlite => {
              let sql = "INSTR(" + c_r.sql + ", " + p_r.sql + ") = 1"
              match ctx.budget.charge_bytes(16, span) {
                Ok(_) =>
                  Ok({
                    sql,
                    prec: PREC_CMP,
                    starts_with_minus: false,
                    starts_with_plus: false,
                  })
                Err(e) => Err(e)
              }
            }
            Postgres | Duckdb | Bigquery | Glaredb => {
              let sql = "STARTS_WITH(" + c_r.sql + ", " + p_r.sql + ")"
              match ctx.budget.charge_bytes(16, span) {
                Ok(_) => Ok(atom_expr(sql))
                Err(e) => Err(e)
              }
            }
            Snowflake => {
              let sql = "STARTSWITH(" + c_r.sql + ", " + p_r.sql + ")"
              match ctx.budget.charge_bytes(15, span) {
                Ok(_) => Ok(atom_expr(sql))
                Err(e) => Err(e)
              }
            }
            Clickhouse => {
              let sql = "startsWith(" + c_r.sql + ", " + p_r.sql + ")"
              match ctx.budget.charge_bytes(15, span) {
                Ok(_) => Ok(atom_expr(sql))
                Err(e) => Err(e)
              }
            }
            Mysql | Redshift => {
              let p_eq = if p_r.prec <= PREC_CMP {
                "(" + p_r.sql + ")"
              } else {
                p_r.sql
              }
              let len_fn = if ctx.dialect == Mysql {
                "CHAR_LENGTH"
              } else {
                "LENGTH"
              }
              let sql = "LEFT(" +
                c_r.sql +
                ", " +
                len_fn +
                "(" +
                p_r.sql +
                ")) = " +
                p_eq
              match ctx.budget.charge_bytes(26 + utf8_byte_len(p_r.sql), span) {
                Ok(_) =>
                  Ok({
                    sql,
                    prec: PREC_CMP,
                    starts_with_minus: false,
                    starts_with_plus: false,
                  })
                Err(e) => Err(e)
              }
            }
            Mssql => {
              // Preserve trailing spaces in both length computation and `=` comparison.
              let sql = "LEFT(CAST(" +
                c_r.sql +
                " AS NVARCHAR(MAX)), LEN(CAST(" +
                p_r.sql +
                " AS NVARCHAR(MAX)) + N'#') - 1) + N'#' = CAST(" +
                p_r.sql +
                " AS NVARCHAR(MAX)) + N'#'"
              match
                ctx.budget.charge_bytes(116 + utf8_byte_len(p_r.sql), span) {
                Ok(_) =>
                  finish_predicate_expr(
                    {
                      sql,
                      prec: PREC_CMP,
                      starts_with_minus: false,
                      starts_with_plus: false,
                    },
                    false,
                    span,
                    ctx,
                  )
                Err(e) => Err(e)
              }
            }
            Oracle => {
              let p_eq = if p_r.prec <= PREC_CMP {
                "(" + p_r.sql + ")"
              } else {
                p_r.sql
              }
              let sql = "SUBSTR(" +
                c_r.sql +
                ", 1, LENGTH(" +
                p_r.sql +
                ")) = " +
                p_eq
              match ctx.budget.charge_bytes(24 + utf8_byte_len(p_r.sql), span) {
                Ok(_) =>
                  finish_predicate_expr(
                    {
                      sql,
                      prec: PREC_CMP,
                      starts_with_minus: false,
                      starts_with_plus: false,
                    },
                    false,
                    span,
                    ctx,
                  )
                Err(e) => Err(e)
              }
            }
            Generic | Ansi => {
              let p_eq = if p_r.prec <= PREC_CMP {
                "(" + p_r.sql + ")"
              } else {
                p_r.sql
              }
              let sql = "SUBSTRING(" +
                c_r.sql +
                ", 1, LENGTH(" +
                p_r.sql +
                ")) = " +
                p_eq
              match ctx.budget.charge_bytes(24 + utf8_byte_len(p_r.sql), span) {
                Ok(_) =>
                  Ok({
                    sql,
                    prec: PREC_CMP,
                    starts_with_minus: false,
                    starts_with_plus: false,
                  })
                Err(e) => Err(e)
              }
            }
          }
        }
        _ =>
          Err(
            SqlError::new(
              InvalidIr,
              "`std.text.starts_with` expects 2 arguments `[prefix, column]`, got \{args.length()}",
              span,
            ),
          )
      }
    "std.text.ends_with" =>
      // RQ order: [suffix, column] -> case-sensitive, LIKE-wildcard-safe, handles empty suffix & NULL
      match args {
        [suffix, col] => {
          let base_ctx = match
            enter_pred_as_scalar_ctx([suffix, col], false, span, ctx) {
            Ok(c) => c
            Err(e) => return Err(e)
          }
          match ctx.dialect {
            Ansi | Oracle =>
              match
                reject_duplicated_opaque_sstring(
                  [suffix, col],
                  "std.text.ends_with",
                  span,
                  base_ctx,
                ) {
                Ok(_) => ()
                Err(e) => return Err(e)
              }
            Mssql | Redshift | Glaredb =>
              match
                reject_duplicated_opaque_sstring(
                  [suffix],
                  "std.text.ends_with",
                  span,
                  base_ctx,
                ) {
                Ok(_) => ()
                Err(e) => return Err(e)
              }
            _ => ()
          }
          let s_r = match render_expr(suffix, with_scalar_ctx(base_ctx)) {
            Ok(v) => v
            Err(e) => return Err(e)
          }
          let c_r = match render_expr(col, with_scalar_ctx(base_ctx)) {
            Ok(v) => v
            Err(e) => return Err(e)
          }
          if ctx.validate_only {
            return Ok(atom_expr("0"))
          }
          match ctx.dialect {
            Sqlite => {
              let c_cat = if c_r.prec < PREC_ATOM {
                "(" + c_r.sql + ")"
              } else {
                c_r.sql
              }
              match suffix.kind {
                Literal(String(lit_s)) | Literal(RawString(lit_s)) => {
                  let k = utf8_byte_len(lit_s)
                  if k == 0 {
                    let sql = "INSTR(" + c_r.sql + ", '') = 1"
                    match ctx.budget.charge_bytes(16, span) {
                      Ok(_) =>
                        Ok({
                          sql,
                          prec: PREC_CMP,
                          starts_with_minus: false,
                          starts_with_plus: false,
                        })
                      Err(e) => Err(e)
                    }
                  } else {
                    let mut starts_with_a = false
                    for ch in lit_s {
                      if ch == 'a' {
                        starts_with_a = true
                      }
                      break
                    }
                    let pad = if starts_with_a { "'b'" } else { "'a'" }
                    let sql = "SUBSTR(CAST(" +
                      pad +
                      " || " +
                      c_cat +
                      " AS BLOB), -" +
                      k.to_string() +
                      ") = CAST(" +
                      s_r.sql +
                      " AS BLOB)"
                    match ctx.budget.charge_bytes(48, span) {
                      Ok(_) =>
                        Ok({
                          sql,
                          prec: PREC_CMP,
                          starts_with_minus: false,
                          starts_with_plus: false,
                        })
                      Err(e) => Err(e)
                    }
                  }
                }
                _ => {
                  let c_blob = "CAST(" + c_r.sql + " AS BLOB)"
                  let s_blob = "CAST(" + s_r.sql + " AS BLOB)"
                  let sql = "LENGTH(" +
                    c_blob +
                    ") >= LENGTH(" +
                    s_blob +
                    ") AND SUBSTR(CAST('x' || " +
                    c_cat +
                    " AS BLOB), LENGTH(" +
                    c_blob +
                    ") - LENGTH(" +
                    s_blob +
                    ") + 2) = " +
                    s_blob
                  match
                    ctx.budget.charge_bytes(
                      96 +
                      utf8_byte_len(c_r.sql) * 2 +
                      utf8_byte_len(s_r.sql) * 2,
                      span,
                    ) {
                    Ok(_) =>
                      Ok({
                        sql,
                        prec: PREC_AND,
                        starts_with_minus: false,
                        starts_with_plus: false,
                      })
                    Err(e) => Err(e)
                  }
                }
              }
            }
            Duckdb | Bigquery => {
              let sql = "ENDS_WITH(" + c_r.sql + ", " + s_r.sql + ")"
              match ctx.budget.charge_bytes(14, span) {
                Ok(_) => Ok(atom_expr(sql))
                Err(e) => Err(e)
              }
            }
            Snowflake => {
              let sql = "ENDSWITH(" + c_r.sql + ", " + s_r.sql + ")"
              match ctx.budget.charge_bytes(13, span) {
                Ok(_) => Ok(atom_expr(sql))
                Err(e) => Err(e)
              }
            }
            Clickhouse => {
              let sql = "endsWith(" + c_r.sql + ", " + s_r.sql + ")"
              match ctx.budget.charge_bytes(13, span) {
                Ok(_) => Ok(atom_expr(sql))
                Err(e) => Err(e)
              }
            }
            Postgres | Mysql | Redshift | Glaredb => {
              let s_eq = if s_r.prec <= PREC_CMP {
                "(" + s_r.sql + ")"
              } else {
                s_r.sql
              }
              let len_fn = match ctx.dialect {
                Mysql => "CHAR_LENGTH"
                _ => "LENGTH"
              }
              let sql = "RIGHT(" +
                c_r.sql +
                ", " +
                len_fn +
                "(" +
                s_r.sql +
                ")) = " +
                s_eq
              match ctx.budget.charge_bytes(28 + utf8_byte_len(s_r.sql), span) {
                Ok(_) =>
                  Ok({
                    sql,
                    prec: PREC_CMP,
                    starts_with_minus: false,
                    starts_with_plus: false,
                  })
                Err(e) => Err(e)
              }
            }
            Mssql => {
              let sql = "RIGHT(CAST(" +
                c_r.sql +
                " AS NVARCHAR(MAX)), LEN(CAST(" +
                s_r.sql +
                " AS NVARCHAR(MAX)) + N'#') - 1) + N'#' = CAST(" +
                s_r.sql +
                " AS NVARCHAR(MAX)) + N'#'"
              match
                ctx.budget.charge_bytes(118 + utf8_byte_len(s_r.sql), span) {
                Ok(_) =>
                  finish_predicate_expr(
                    {
                      sql,
                      prec: PREC_CMP,
                      starts_with_minus: false,
                      starts_with_plus: false,
                    },
                    false,
                    span,
                    ctx,
                  )
                Err(e) => Err(e)
              }
            }
            Oracle => {
              let s_eq = if s_r.prec <= PREC_CMP {
                "(" + s_r.sql + ")"
              } else {
                s_r.sql
              }
              let sql = "LENGTH(" +
                c_r.sql +
                ") >= LENGTH(" +
                s_r.sql +
                ") AND SUBSTR(" +
                c_r.sql +
                ", LENGTH(" +
                c_r.sql +
                ") - LENGTH(" +
                s_r.sql +
                ") + 1, LENGTH(" +
                s_r.sql +
                ")) = " +
                s_eq
              match
                ctx.budget.charge_bytes(
                  46 + utf8_byte_len(c_r.sql) * 2 + utf8_byte_len(s_r.sql) * 3,
                  span,
                ) {
                Ok(_) =>
                  finish_predicate_expr(
                    {
                      sql,
                      prec: PREC_AND,
                      starts_with_minus: false,
                      starts_with_plus: false,
                    },
                    false,
                    span,
                    ctx,
                  )
                Err(e) => Err(e)
              }
            }
            Generic | Ansi => {
              let s_eq = if s_r.prec <= PREC_CMP {
                "(" + s_r.sql + ")"
              } else {
                s_r.sql
              }
              let sql = "LENGTH(" +
                c_r.sql +
                ") >= LENGTH(" +
                s_r.sql +
                ") AND SUBSTRING(" +
                c_r.sql +
                ", LENGTH(" +
                c_r.sql +
                ") - LENGTH(" +
                s_r.sql +
                ") + 1, LENGTH(" +
                s_r.sql +
                ")) = " +
                s_eq
              match
                ctx.budget.charge_bytes(
                  48 + utf8_byte_len(c_r.sql) * 2 + utf8_byte_len(s_r.sql) * 3,
                  span,
                ) {
                Ok(_) =>
                  Ok({
                    sql,
                    prec: PREC_AND,
                    starts_with_minus: false,
                    starts_with_plus: false,
                  })
                Err(e) => Err(e)
              }
            }
          }
        }
        _ =>
          Err(
            SqlError::new(
              InvalidIr,
              "`std.text.ends_with` expects 2 arguments `[suffix, column]`, got \{args.length()}",
              span,
            ),
          )
      }
    "std.math.abs" => expect_1_func("ABS", name, args, span, ctx)
    "std.math.round" =>
      // 1-arg: [col] -> ROUND(col) (MSSQL requires 2-arg `ROUND(col, 0)`);
      // 2-arg: [digits, col] -> ROUND(col, digits) (PG/GlareDB cast to NUMERIC; Redshift uses native ROUND).
      match args {
        [col] =>
          match ctx.dialect {
            Mssql => {
              let col_r = match render_expr(col, scalar_ctx) {
                Ok(v) => v
                Err(e) => return Err(e)
              }
              if ctx.validate_only {
                return Ok(atom_expr("0"))
              }
              let sql = "ROUND(" + col_r.sql + ", 0)"
              match ctx.budget.charge_bytes(12, span) {
                Ok(_) => finish_scalar_expr(atom_expr(sql), span, ctx)
                Err(e) => Err(e)
              }
            }
            _ =>
              match render_sql_func("ROUND", [col], span, scalar_ctx) {
                Ok(r) => finish_scalar_expr(r, span, ctx)
                Err(e) => Err(e)
              }
          }
        [digits, col] =>
          match ctx.dialect {
            Postgres | Glaredb => {
              let col_r = match render_expr(col, scalar_ctx) {
                Ok(v) => v
                Err(e) => return Err(e)
              }
              let digits_r = match render_expr(digits, scalar_ctx) {
                Ok(v) => v
                Err(e) => return Err(e)
              }
              if ctx.validate_only {
                return Ok(atom_expr("0"))
              }
              let sql = "ROUND(CAST(" +
                col_r.sql +
                " AS NUMERIC), " +
                digits_r.sql +
                ")"
              match ctx.budget.charge_bytes(26, span) {
                Ok(_) => Ok(atom_expr(sql))
                Err(e) => Err(e)
              }
            }
            _ =>
              match render_sql_func("ROUND", [col, digits], span, scalar_ctx) {
                Ok(r) => finish_scalar_expr(r, span, ctx)
                Err(e) => Err(e)
              }
          }
        _ =>
          Err(
            SqlError::new(
              InvalidIr,
              "`std.math.round` expects 1 or 2 arguments, got \{args.length()}",
              span,
            ),
          )
      }
    "std.math.floor" => generic_only_math_1("FLOOR", name, args, span, ctx)
    "std.math.ceil" =>
      generic_only_math_1(
        if ctx.dialect == Mssql {
          "CEILING"
        } else {
          "CEIL"
        },
        name,
        args,
        span,
        ctx,
      )
    "std.math.sqrt" => generic_only_math_1("SQRT", name, args, span, ctx)
    "std.math.ln" =>
      generic_only_math_1(
        if ctx.dialect == Mssql {
          "LOG"
        } else {
          "LN"
        },
        name,
        args,
        span,
        ctx,
      )
    "std.math.log10" =>
      match ctx.dialect {
        Oracle | Snowflake =>
          match args {
            [a] => {
              let a_r = match render_expr(a, scalar_ctx) {
                Ok(v) => v
                Err(e) => return Err(e)
              }
              if ctx.validate_only {
                return Ok(atom_expr("0"))
              }
              let sql = "LOG(10, " + a_r.sql + ")"
              match ctx.budget.charge_bytes(10, span) {
                Ok(_) => finish_scalar_expr(atom_expr(sql), span, ctx)
                Err(e) => Err(e)
              }
            }
            _ =>
              Err(
                SqlError::new(
                  InvalidIr,
                  "`std.math.log10` expects 1 argument, got \{args.length()}",
                  span,
                ),
              )
          }
        Redshift => generic_only_math_1("LOG", name, args, span, ctx)
        _ => generic_only_math_1("LOG10", name, args, span, ctx)
      }
    "std.math.exp" => generic_only_math_1("EXP", name, args, span, ctx)
    "std.math.cos" => generic_only_math_1("COS", name, args, span, ctx)
    "std.math.sin" => generic_only_math_1("SIN", name, args, span, ctx)
    "std.math.tan" => generic_only_math_1("TAN", name, args, span, ctx)
    "std.math.acos" => generic_only_math_1("ACOS", name, args, span, ctx)
    "std.math.asin" => generic_only_math_1("ASIN", name, args, span, ctx)
    "std.math.atan" => generic_only_math_1("ATAN", name, args, span, ctx)
    "std.math.degrees" =>
      if ctx.dialect == Sqlite && ctx.policy.sqlite_profile == Minimal {
        Err(
          SqlError::new(
            UnsupportedFeature,
            "`std.math.degrees` is not supported in `sql.sqlite` under `SqliteProfile::Minimal`",
            span,
            hint="use `SqliteProfile::MathExtensions` (default) for SQLite builds with SQLITE_ENABLE_MATH_FUNCTIONS",
          ),
        )
      } else {
        match ctx.dialect {
          Bigquery | Oracle =>
            match args {
              [a] => {
                let a_r = match render_expr(a, scalar_ctx) {
                  Ok(v) => v
                  Err(e) => return Err(e)
                }
                if ctx.validate_only {
                  return Ok(atom_expr("0"))
                }
                let a_sql = if a_r.prec < PREC_MUL {
                  "(" + a_r.sql + ")"
                } else {
                  a_r.sql
                }
                let sql = "(" + a_sql + " * (180.0 / ACOS(-1)))"
                match ctx.budget.charge_bytes(28, span) {
                  Ok(_) => finish_scalar_expr(atom_expr(sql), span, ctx)
                  Err(e) => Err(e)
                }
              }
              _ =>
                Err(
                  SqlError::new(
                    InvalidIr,
                    "`std.math.degrees` expects 1 argument, got \{args.length()}",
                    span,
                  ),
                )
            }
          Mssql =>
            match args {
              [a] => {
                let a_r = match render_expr(a, scalar_ctx) {
                  Ok(v) => v
                  Err(e) => return Err(e)
                }
                if ctx.validate_only {
                  return Ok(atom_expr("0"))
                }
                let sql = "DEGREES(CAST(" + a_r.sql + " AS FLOAT))"
                match ctx.budget.charge_bytes(25, span) {
                  Ok(_) => finish_scalar_expr(atom_expr(sql), span, ctx)
                  Err(e) => Err(e)
                }
              }
              _ =>
                Err(
                  SqlError::new(
                    InvalidIr,
                    "`std.math.degrees` expects 1 argument, got \{args.length()}",
                    span,
                  ),
                )
            }
          _ => expect_1_func("DEGREES", name, args, span, ctx)
        }
      }
    "std.math.radians" =>
      if ctx.dialect == Sqlite && ctx.policy.sqlite_profile == Minimal {
        Err(
          SqlError::new(
            UnsupportedFeature,
            "`std.math.radians` is not supported in `sql.sqlite` under `SqliteProfile::Minimal`",
            span,
            hint="use `SqliteProfile::MathExtensions` (default) for SQLite builds with SQLITE_ENABLE_MATH_FUNCTIONS",
          ),
        )
      } else {
        match ctx.dialect {
          Bigquery | Oracle =>
            match args {
              [a] => {
                let a_r = match render_expr(a, scalar_ctx) {
                  Ok(v) => v
                  Err(e) => return Err(e)
                }
                if ctx.validate_only {
                  return Ok(atom_expr("0"))
                }
                let a_sql = if a_r.prec < PREC_MUL {
                  "(" + a_r.sql + ")"
                } else {
                  a_r.sql
                }
                let sql = "(" + a_sql + " * (ACOS(-1) / 180.0))"
                match ctx.budget.charge_bytes(28, span) {
                  Ok(_) => finish_scalar_expr(atom_expr(sql), span, ctx)
                  Err(e) => Err(e)
                }
              }
              _ =>
                Err(
                  SqlError::new(
                    InvalidIr,
                    "`std.math.radians` expects 1 argument, got \{args.length()}",
                    span,
                  ),
                )
            }
          Mssql =>
            match args {
              [a] => {
                let a_r = match render_expr(a, scalar_ctx) {
                  Ok(v) => v
                  Err(e) => return Err(e)
                }
                if ctx.validate_only {
                  return Ok(atom_expr("0"))
                }
                let sql = "RADIANS(CAST(" + a_r.sql + " AS FLOAT))"
                match ctx.budget.charge_bytes(25, span) {
                  Ok(_) => finish_scalar_expr(atom_expr(sql), span, ctx)
                  Err(e) => Err(e)
                }
              }
              _ =>
                Err(
                  SqlError::new(
                    InvalidIr,
                    "`std.math.radians` expects 1 argument, got \{args.length()}",
                    span,
                  ),
                )
            }
          _ => expect_1_func("RADIANS", name, args, span, ctx)
        }
      }
    "std.math.pi" =>
      if ctx.dialect == Sqlite && ctx.policy.sqlite_profile == Minimal {
        Err(
          SqlError::new(
            UnsupportedFeature,
            "`std.math.pi` is not supported in `sql.sqlite` under `SqliteProfile::Minimal`",
            span,
            hint="use `SqliteProfile::MathExtensions` (default) for SQLite builds with SQLITE_ENABLE_MATH_FUNCTIONS",
          ),
        )
      } else {
        match args {
          [] =>
            if ctx.validate_only {
              Ok(atom_expr("0"))
            } else {
              let sql = match ctx.dialect {
                Oracle | Bigquery => "ACOS(-1)"
                _ => "PI()"
              }
              match ctx.budget.charge_bytes(utf8_byte_len(sql), span) {
                Ok(_) => finish_scalar_expr(atom_expr(sql), span, ctx)
                Err(e) => Err(e)
              }
            }
          _ =>
            Err(
              SqlError::new(
                InvalidIr,
                "`std.math.pi` expects 0 arguments, got \{args.length()}",
                span,
              ),
            )
        }
      }
    "std.math.log" =>
      // RQ order: [base, col] -> Oracle/Snowflake `LOG(base, col)`; Redshift `LOG(col) / LOG(base)`;
      // all other dialects `LOG10(col) / LOG10(base)` (each operand evaluated once).
      if ctx.dialect == Sqlite && ctx.policy.sqlite_profile == Minimal {
        Err(
          SqlError::new(
            UnsupportedFeature,
            "`std.math.log` is not supported in `sql.sqlite` under `SqliteProfile::Minimal`",
            span,
            hint="use `SqliteProfile::MathExtensions` (default) for SQLite builds with SQLITE_ENABLE_MATH_FUNCTIONS",
          ),
        )
      } else {
        match args {
          [base, col] =>
            match ctx.dialect {
              Oracle | Snowflake =>
                match render_sql_func("LOG", [base, col], span, scalar_ctx) {
                  Ok(r) => finish_scalar_expr(r, span, ctx)
                  Err(e) => Err(e)
                }
              Redshift => {
                let col_r = match render_expr(col, scalar_ctx) {
                  Ok(v) => v
                  Err(e) => return Err(e)
                }
                let base_r = match render_expr(base, scalar_ctx) {
                  Ok(v) => v
                  Err(e) => return Err(e)
                }
                if ctx.validate_only {
                  return Ok(atom_expr("0"))
                }
                let sql = "LOG(" + col_r.sql + ") / LOG(" + base_r.sql + ")"
                match ctx.budget.charge_bytes(16, span) {
                  Ok(_) =>
                    finish_scalar_expr(
                      {
                        sql,
                        prec: PREC_MUL,
                        starts_with_minus: false,
                        starts_with_plus: false,
                      },
                      span,
                      ctx,
                    )
                  Err(e) => Err(e)
                }
              }
              _ => {
                let col_r = match render_expr(col, scalar_ctx) {
                  Ok(v) => v
                  Err(e) => return Err(e)
                }
                let base_r = match render_expr(base, scalar_ctx) {
                  Ok(v) => v
                  Err(e) => return Err(e)
                }
                if ctx.validate_only {
                  return Ok(atom_expr("0"))
                }
                let sql = "LOG10(" + col_r.sql + ") / LOG10(" + base_r.sql + ")"
                match ctx.budget.charge_bytes(20, span) {
                  Ok(_) =>
                    finish_scalar_expr(
                      {
                        sql,
                        prec: PREC_MUL,
                        starts_with_minus: false,
                        starts_with_plus: false,
                      },
                      span,
                      ctx,
                    )
                  Err(e) => Err(e)
                }
              }
            }
          _ =>
            Err(
              SqlError::new(
                InvalidIr,
                "`std.math.log` expects 2 arguments `[base, value]`, got \{args.length()}",
                span,
              ),
            )
        }
      }
    "std.math.pow" =>
      // RQ order: [exp, base] -> SQL: POWER(base, exp)
      match ctx.dialect {
        Sqlite if ctx.policy.sqlite_profile == Minimal =>
          Err(
            SqlError::new(
              UnsupportedFeature,
              "`std.math.pow` is not supported in `sql.sqlite` under `SqliteProfile::Minimal`",
              span,
              hint="use `SqliteProfile::MathExtensions` (default) for SQLite builds with SQLITE_ENABLE_MATH_FUNCTIONS",
            ),
          )
        _ =>
          match args {
            [exp, base] =>
              match render_sql_func("POWER", [base, exp], span, scalar_ctx) {
                Ok(r) => finish_scalar_expr(r, span, ctx)
                Err(e) => Err(e)
              }
            _ =>
              Err(
                SqlError::new(
                  InvalidIr,
                  "`std.math.pow` expects 2 arguments `[exponent, base]`, got \{args.length()}",
                  span,
                ),
              )
          }
      }
    "std.date.to_text" =>
      // RQ order: [format, column]
      match args {
        [fmt, col] =>
          match ctx.dialect {
            Ansi | Snowflake | Glaredb =>
              Err(
                SqlError::new(
                  UnsupportedFeature,
                  "`std.date.to_text` is not supported in `\{ctx.dialect.as_str()}`",
                  span,
                  hint="use a dialect with verified date formatting support such as `sql.postgres`, `sql.duckdb`, `sql.sqlite`, `sql.mysql`, `sql.mssql`, or `sql.oracle`",
                ),
              )
            Sqlite => render_sql_func("STRFTIME", [fmt, col], span, scalar_ctx)
            Generic => render_sql_func("TO_CHAR", [col, fmt], span, scalar_ctx)
            Postgres | Redshift | Oracle | Mssql => {
              let mut fmt_expr = fmt
              let fmt_visited : Array[Int32] = []
              while true {
                match fmt_expr.kind {
                  ColumnRef(cid) =>
                    if fmt_visited.contains(cid) {
                      break
                    } else {
                      match ctx.bindings.get(cid) {
                        Some(Inline(inner)) => {
                          fmt_visited.push(cid)
                          fmt_expr = inner
                        }
                        _ => break
                      }
                    }
                  _ => break
                }
              }
              let raw_fmt : String = match fmt_expr.kind {
                Literal(String(s)) | Literal(RawString(s)) => s
                _ => {
                  let fn_label = if ctx.dialect == Mssql {
                    "FORMAT"
                  } else {
                    "TO_CHAR"
                  }
                  return Err(
                    SqlError::new(
                      UnsupportedFeature,
                      "`std.date.to_text` requires a static format string literal in `\{ctx.dialect.as_str()}` to translate PRQL chrono directives to `\{fn_label}`",
                      fmt.span,
                      hint="pass a string literal such as `\"%Y-%m-%d\"`",
                    ),
                  )
                }
              }
              let translated_pat = match ctx.dialect {
                Mssql =>
                  match translate_chrono_to_mssql_format(raw_fmt, fmt.span) {
                    Ok(p) => p
                    Err(e) => return Err(e)
                  }
                Oracle =>
                  match translate_chrono_to_oracle_to_char(raw_fmt, fmt.span) {
                    Ok(p) => p
                    Err(e) => return Err(e)
                  }
                _ =>
                  match translate_chrono_to_pg_to_char(raw_fmt, fmt.span) {
                    Ok(p) => p
                    Err(e) => return Err(e)
                  }
              }
              let col_r = match render_expr(col, scalar_ctx) {
                Ok(v) => v
                Err(e) => return Err(e)
              }
              let (q_pat, _) = match
                quote_string_literal(translated_pat, ctx.dialect, fmt.span) {
                Ok(p) => p
                Err(e) => return Err(e)
              }
              if ctx.validate_only {
                return Ok(atom_expr("0"))
              }
              let sql_fn = if ctx.dialect == Mssql {
                "FORMAT"
              } else {
                "TO_CHAR"
              }
              let sql = sql_fn + "(" + col_r.sql + ", " + q_pat + ")"
              match ctx.budget.charge_bytes(12 + utf8_byte_len(q_pat), span) {
                Ok(_) => finish_scalar_expr(atom_expr(sql), span, ctx)
                Err(e) => Err(e)
              }
            }
            Mysql => {
              let mut fmt_expr = fmt
              let fmt_visited : Array[Int32] = []
              while true {
                match fmt_expr.kind {
                  ColumnRef(cid) =>
                    if fmt_visited.contains(cid) {
                      break
                    } else {
                      match ctx.bindings.get(cid) {
                        Some(Inline(inner)) => {
                          fmt_visited.push(cid)
                          fmt_expr = inner
                        }
                        _ => break
                      }
                    }
                  _ => break
                }
              }
              let raw_fmt : String = match fmt_expr.kind {
                Literal(String(s)) | Literal(RawString(s)) => s
                _ =>
                  return Err(
                    SqlError::new(
                      UnsupportedFeature,
                      "`std.date.to_text` requires a static format string literal in `sql.mysql` to translate PRQL chrono directives to `DATE_FORMAT`",
                      fmt.span,
                      hint="pass a string literal such as `\"%Y-%m-%d\"`",
                    ),
                  )
              }
              let my_pat = match
                translate_chrono_to_mysql_date_format(raw_fmt, fmt.span) {
                Ok(p) => p
                Err(e) => return Err(e)
              }
              let col_r = match render_expr(col, scalar_ctx) {
                Ok(v) => v
                Err(e) => return Err(e)
              }
              let (q_pat, _) = match
                quote_string_literal(my_pat, Mysql, fmt.span) {
                Ok(p) => p
                Err(e) => return Err(e)
              }
              if ctx.validate_only {
                return Ok(atom_expr("0"))
              }
              let sql = "DATE_FORMAT(" + col_r.sql + ", " + q_pat + ")"
              match ctx.budget.charge_bytes(16 + utf8_byte_len(q_pat), span) {
                Ok(_) => Ok(atom_expr(sql))
                Err(e) => Err(e)
              }
            }
            Duckdb => render_sql_func("STRFTIME", [col, fmt], span, scalar_ctx)
            Clickhouse =>
              render_sql_func("formatDateTime", [col, fmt], span, scalar_ctx)
            Bigquery => {
              let mut col_expr = col
              let col_visited : Array[Int32] = []
              while true {
                match col_expr.kind {
                  ColumnRef(cid) =>
                    if col_visited.contains(cid) {
                      break
                    } else {
                      match ctx.bindings.get(cid) {
                        Some(Inline(inner)) => {
                          col_visited.push(cid)
                          col_expr = inner
                        }
                        _ => break
                      }
                    }
                  _ => break
                }
              }
              let bq_fn = match col_expr.kind {
                Literal(Date(_)) => "FORMAT_DATE"
                Literal(Time(_)) => "FORMAT_TIME"
                Cast(_, ty) =>
                  match ascii_to_lower(trim_ascii_ws(ty)) {
                    "date" => "FORMAT_DATE"
                    "time" => "FORMAT_TIME"
                    "datetime" => "FORMAT_DATETIME"
                    _ => "FORMAT_TIMESTAMP"
                  }
                _ => "FORMAT_TIMESTAMP"
              }
              render_sql_func(bq_fn, [fmt, col], span, scalar_ctx)
            }
          }
        _ =>
          Err(
            SqlError::new(
              InvalidIr,
              "`std.date.to_text` expects 2 arguments `[format, column]`, got \{args.length()}",
              span,
            ),
          )
      }
    "std.regex" =>
      match args {
        [text, pat] => render_regex(text, pat, span, ctx)
        _ =>
          Err(
            SqlError::new(
              InvalidIr,
              "`std.regex` expects 2 arguments `[text, pattern]`, got \{args.length()}",
              span,
            ),
          )
      }
    "std.count" => {
      let arg_ctx = match require_aggregate_ctx(name, span, ctx) {
        Ok(c) => c
        Err(e) => return Err(e)
      }
      match args {
        [] =>
          if ctx.validate_only {
            Ok(atom_expr("0"))
          } else {
            match ctx.budget.charge_bytes(8, span) {
              Ok(_) => finish_scalar_expr(atom_expr("COUNT(*)"), span, ctx)
              Err(e) => Err(e)
            }
          }
        [x] =>
          match validate_discarded_expr(x, arg_ctx) {
            Ok(_) =>
              if ctx.validate_only {
                Ok(atom_expr("0"))
              } else {
                match ctx.budget.charge_bytes(8, span) {
                  Ok(_) => finish_scalar_expr(atom_expr("COUNT(*)"), span, ctx)
                  Err(e) => Err(e)
                }
              }
            Err(e) => Err(e)
          }
        _ =>
          Err(
            SqlError::new(
              InvalidIr,
              "`std.count` expects 0 or 1 argument, got \{args.length()}",
              span,
            ),
          )
      }
    }
    "std.sum" => {
      let arg_ctx = match require_aggregate_ctx(name, span, ctx) {
        Ok(c) => c
        Err(e) => return Err(e)
      }
      let sum = match expect_1_func("SUM", name, args, span, arg_ctx) {
        Ok(r) => r
        Err(e) => return Err(e)
      }
      if ctx.validate_only {
        return Ok(sum)
      }
      match ctx.budget.charge_bytes(13, span) {
        Ok(_) =>
          finish_scalar_expr(
            atom_expr("COALESCE(" + sum.sql + ", 0)"),
            span,
            ctx,
          )
        Err(e) => Err(e)
      }
    }
    "std.average" => {
      let arg_ctx = match require_aggregate_ctx(name, span, ctx) {
        Ok(c) => c
        Err(e) => return Err(e)
      }
      match expect_1_func("AVG", name, args, span, arg_ctx) {
        Ok(r) => finish_scalar_expr(r, span, ctx)
        Err(e) => Err(e)
      }
    }
    "std.min" => {
      let arg_ctx = match require_aggregate_ctx(name, span, ctx) {
        Ok(c) => c
        Err(e) => return Err(e)
      }
      match expect_1_func("MIN", name, args, span, arg_ctx) {
        Ok(r) => finish_scalar_expr(r, span, ctx)
        Err(e) => Err(e)
      }
    }
    "std.max" => {
      let arg_ctx = match require_aggregate_ctx(name, span, ctx) {
        Ok(c) => c
        Err(e) => return Err(e)
      }
      match expect_1_func("MAX", name, args, span, arg_ctx) {
        Ok(r) => finish_scalar_expr(r, span, ctx)
        Err(e) => Err(e)
      }
    }
    "std.any" => {
      let arg_ctx = match require_aggregate_ctx(name, span, ctx) {
        Ok(c) => c
        Err(e) => return Err(e)
      }
      match args {
        [x] =>
          match ctx.dialect {
            Generic | Postgres | Duckdb | Ansi | Redshift | Glaredb =>
              render_sql_func("BOOL_OR", [x], span, arg_ctx)
            Bigquery => render_sql_func("LOGICAL_OR", [x], span, arg_ctx)
            Snowflake => render_sql_func("BOOLOR_AGG", [x], span, arg_ctx)
            Mssql | Oracle => {
              // Oracle `as bool` and boolean literals already render strictly to `{0, 1, NULL}` in scalar context.
              let is_direct_01 = match x.kind {
                Literal(Bool(_)) => true
                Cast(_, ty) if ctx.dialect == Oracle => {
                  let lt = ascii_to_lower(ty)
                  lt == "bool" || lt == "boolean"
                }
                _ => false
              }
              if is_direct_01 {
                let val_r = match render_expr(x, with_scalar_ctx(arg_ctx)) {
                  Ok(v) => v
                  Err(e) => return Err(e)
                }
                if ctx.validate_only {
                  return Ok(atom_expr("0"))
                }
                let sql = "MAX(" + val_r.sql + ")"
                return match ctx.budget.charge_bytes(6, span) {
                  Ok(_) => finish_scalar_expr(atom_expr(sql), span, ctx)
                  Err(e) => Err(e)
                }
              }
              // Preserve 3-valued NULL semantics on MSSQL/Oracle (`[NULL, NULL] -> NULL`, `[] -> NULL`).
              let two_val = expr_is_two_valued_pred(x, ctx.dialect)
              let wrapped_ctx = match
                enter_force_pred_as_scalar_ctx([x], two_val, span, arg_ctx) {
                Ok(c) => c
                Err(e) => return Err(e)
              }
              let pred_r = match
                render_expr(x, with_predicate_ctx(wrapped_ctx)) {
                Ok(v) => v
                Err(e) => return Err(e)
              }
              if ctx.validate_only {
                return Ok(atom_expr("0"))
              }
              let wrapped = match
                wrap_pred_as_scalar(pred_r, two_val, span, arg_ctx) {
                Ok(w) => w
                Err(e) => return Err(e)
              }
              let sql = "MAX(" + wrapped.sql + ")"
              match ctx.budget.charge_bytes(6, span) {
                Ok(_) => finish_scalar_expr(atom_expr(sql), span, ctx)
                Err(e) => Err(e)
              }
            }
            Sqlite | Mysql | Clickhouse => {
              let r = match render_expr(x, arg_ctx) {
                Ok(v) => v
                Err(e) => return Err(e)
              }
              if ctx.validate_only {
                return Ok(atom_expr("0"))
              }
              let x_sql = if r.prec <= PREC_CMP {
                "(" + r.sql + ")"
              } else {
                r.sql
              }
              let sql = "MAX(" + x_sql + " <> 0)"
              match ctx.budget.charge_bytes(14, span) {
                Ok(_) => Ok(atom_expr(sql))
                Err(e) => Err(e)
              }
            }
          }
        _ =>
          Err(
            SqlError::new(
              InvalidIr,
              "`std.any` expects 1 argument, got \{args.length()}",
              span,
            ),
          )
      }
    }
    "std.every" => {
      let arg_ctx = match require_aggregate_ctx(name, span, ctx) {
        Ok(c) => c
        Err(e) => return Err(e)
      }
      match args {
        [x] =>
          match ctx.dialect {
            Generic | Postgres | Duckdb | Ansi | Redshift | Glaredb =>
              render_sql_func("BOOL_AND", [x], span, arg_ctx)
            Bigquery => render_sql_func("LOGICAL_AND", [x], span, arg_ctx)
            Snowflake => render_sql_func("BOOLAND_AGG", [x], span, arg_ctx)
            Mssql | Oracle => {
              let is_direct_01 = match x.kind {
                Literal(Bool(_)) => true
                Cast(_, ty) if ctx.dialect == Oracle => {
                  let lt = ascii_to_lower(ty)
                  lt == "bool" || lt == "boolean"
                }
                _ => false
              }
              if is_direct_01 {
                let val_r = match render_expr(x, with_scalar_ctx(arg_ctx)) {
                  Ok(v) => v
                  Err(e) => return Err(e)
                }
                if ctx.validate_only {
                  return Ok(atom_expr("0"))
                }
                let sql = "MIN(" + val_r.sql + ")"
                return match ctx.budget.charge_bytes(6, span) {
                  Ok(_) => finish_scalar_expr(atom_expr(sql), span, ctx)
                  Err(e) => Err(e)
                }
              }
              let two_val = expr_is_two_valued_pred(x, ctx.dialect)
              let wrapped_ctx = match
                enter_force_pred_as_scalar_ctx([x], two_val, span, arg_ctx) {
                Ok(c) => c
                Err(e) => return Err(e)
              }
              let pred_r = match
                render_expr(x, with_predicate_ctx(wrapped_ctx)) {
                Ok(v) => v
                Err(e) => return Err(e)
              }
              if ctx.validate_only {
                return Ok(atom_expr("0"))
              }
              let wrapped = match
                wrap_pred_as_scalar(pred_r, two_val, span, arg_ctx) {
                Ok(w) => w
                Err(e) => return Err(e)
              }
              let sql = "MIN(" + wrapped.sql + ")"
              match ctx.budget.charge_bytes(6, span) {
                Ok(_) => finish_scalar_expr(atom_expr(sql), span, ctx)
                Err(e) => Err(e)
              }
            }
            Sqlite | Mysql | Clickhouse => {
              let r = match render_expr(x, arg_ctx) {
                Ok(v) => v
                Err(e) => return Err(e)
              }
              if ctx.validate_only {
                return Ok(atom_expr("0"))
              }
              let x_sql = if r.prec <= PREC_CMP {
                "(" + r.sql + ")"
              } else {
                r.sql
              }
              let sql = "MIN(" + x_sql + " <> 0)"
              match ctx.budget.charge_bytes(14, span) {
                Ok(_) => Ok(atom_expr(sql))
                Err(e) => Err(e)
              }
            }
          }
        _ =>
          Err(
            SqlError::new(
              InvalidIr,
              "`std.every` expects 1 argument, got \{args.length()}",
              span,
            ),
          )
      }
    }
    "std.stddev" => {
      let arg_ctx = match require_aggregate_ctx(name, span, ctx) {
        Ok(c) => c
        Err(e) => return Err(e)
      }
      let res = match ctx.dialect {
        Sqlite =>
          Err(
            SqlError::new(
              UnsupportedFeature,
              "`std.stddev` is not supported in `sql.sqlite` (SQLite has no built-in STDDEV aggregate)",
              span,
              hint="use `sql.generic`",
            ),
          )
        Clickhouse => expect_1_func("stddevSamp", name, args, span, arg_ctx)
        Mysql | Oracle | Redshift =>
          expect_1_func("STDDEV_SAMP", name, args, span, arg_ctx)
        Mssql => expect_1_func("STDEV", name, args, span, arg_ctx)
        Generic | Postgres | Duckdb | Bigquery | Ansi | Snowflake | Glaredb =>
          expect_1_func("STDDEV", name, args, span, arg_ctx)
      }
      match res {
        Ok(r) => finish_scalar_expr(r, span, ctx)
        Err(e) => Err(e)
      }
    }
    "std.lag"
    | "std.lead"
    | "std.first"
    | "std.last"
    | "std.rank"
    | "std.rank_dense"
    | "std.row_number" =>
      Err(
        SqlError::new(
          InvalidIr,
          "window function `\{name}` is only allowed at the top level of an atomic `Compute(window: Some(...))`",
          span,
        ),
      )
    _ =>
      Err(
        SqlError::new(
          UnsupportedFeature,
          "builtin function `\{name}` is not supported in SQL backend",
          span,
        ),
      )
  }
}

///|
/// Enforce B6 aggregate context guardrail and return a child context with
/// `allow_aggregates: false` for rendering aggregate function arguments.
fn require_aggregate_ctx(
  prql_name : String,
  span : @syntax.Span,
  ctx : ExprRenderCtx,
) -> Result[ExprRenderCtx, SqlError] {
  if !ctx.allow_aggregates {
    return Err(
      SqlError::new(
        InvalidIr,
        "aggregate function `\{prql_name}` is not allowed in this SQL expression context (or nested inside another aggregate)",
        span,
      ),
    )
  }
  Ok({ ..ctx, allow_aggregates: false, allow_windows: false, context: Scalar, })
}

///|
/// Parse one `ROWS`/`RANGE` window frame boundary into `(optional_signed_offset, sql_bound)`.
/// Rejects non-integer constants (`UnsupportedFeature`) and `-9223372036854775808` (`InvalidIr`, prevents `-INT64_MIN` overflow).
fn parse_window_frame_bound(
  bound : @rq.Expr?,
  is_start : Bool,
) -> Result[(Int64?, String), SqlError] {
  match bound {
    None =>
      Ok(
        (
          None,
          if is_start {
            "UNBOUNDED PRECEDING"
          } else {
            "UNBOUNDED FOLLOWING"
          },
        ),
      )
    Some(expr) =>
      match eval_const_int64(expr) {
        None =>
          Err(
            SqlError::new(
              UnsupportedFeature,
              "window frame bound must be a static integer constant",
              expr.span,
              hint="use an integer offset such as `-2..0`, `..0`, or `0..`",
            ),
          )
        Some(v) if v == -9223372036854775808L =>
          Err(
            SqlError::new(
              InvalidIr,
              "window frame bound `-9223372036854775808` overflows 64-bit signed integer offset",
              expr.span,
            ),
          )
        Some(0L) => Ok((Some(0L), "CURRENT ROW"))
        Some(v) if v < 0L => Ok((Some(v), (-v).to_string() + " PRECEDING"))
        Some(v) => Ok((Some(v), v.to_string() + " FOLLOWING"))
      }
  }
}

///|
/// Render an `OVER ([PARTITION BY ...] [ORDER BY ...] [ROWS|RANGE BETWEEN ... AND ...])` clause.
/// Enforces `allow_aggregates = false`, `allow_windows = false`, and clears `order_by_aliases`
/// inside `OVER (...)` so window clauses never suffer alias capture or nested windows/aggregates.
fn render_over_clause(
  partition : Array[Int32],
  sort : Array[@rq.ColumnSort],
  frame : @rq.WindowFrame?,
  span : @syntax.Span,
  ctx : ExprRenderCtx,
  placeholder_order~ : String? = None,
) -> Result[String, SqlError] {
  let keep_alias_guard = match ctx.dialect {
    Clickhouse | Duckdb | Bigquery | Snowflake => true
    _ => false
  }
  let over_ctx : ExprRenderCtx = {
    ..ctx,
    allow_aggregates: false,
    allow_windows: false,
    context: Scalar,
    order_by_aliases: if keep_alias_guard {
      ctx.order_by_aliases
    } else {
      None
    },
    order_by_has_wildcard: if keep_alias_guard {
      ctx.order_by_has_wildcard
    } else {
      false
    },
  }
  let parts : Array[String] = []
  let mut overhead : Int32 = 8
  if !partition.is_empty() {
    // BigQuery, Redshift, and MSSQL forbid constant/literal expressions in window `PARTITION BY`
    // (BigQuery additionally forbids `FLOAT64`). Validate every key in BOTH `validate_only` and
    // emission modes, omit pure constants (semantically single partition), and keep BigQuery's float check.
    let eff_partition : Array[Int32] = []
    for pcid in partition {
      let pspan = match over_ctx.query.column_meta(pcid) {
        Some(m) => m.span
        None => span
      }
      if ctx.dialect == Bigquery ||
        ctx.dialect == Redshift ||
        ctx.dialect == Mssql {
        let key_ref : @rq.Expr = { kind: ColumnRef(pcid), span: pspan, }
        if binding_expr_is_pure_constant(key_ref, over_ctx.bindings, []) {
          let val_over_ctx : ExprRenderCtx = {
            ..over_ctx,
            validate_only: true,
          }
          match render_expr(key_ref, val_over_ctx) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
          continue
        }
        if ctx.dialect == Bigquery &&
          expr_is_statically_float(
            key_ref,
            over_ctx.bindings,
            over_ctx.known_float_cids,
            [],
          ) {
          return Err(
            SqlError::new(
              UnsupportedFeature,
              "BigQuery window `PARTITION BY` does not support `FLOAT64` expressions",
              pspan,
              hint="cast the partition key to `INT64`, `NUMERIC`, or `STRING` before `group`",
            ),
          )
        }
      }
      eff_partition.push(pcid)
    }
    if ctx.validate_only {
      for pcid in eff_partition {
        let pspan = match over_ctx.query.column_meta(pcid) {
          Some(m) => m.span
          None => span
        }
        match render_expr({ kind: ColumnRef(pcid), span: pspan, }, over_ctx) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
      }
    } else if !eff_partition.is_empty() {
      let pb = StringBuilder()
      pb.write_string("PARTITION BY ")
      for i in 0..<eff_partition.length() {
        if i > 0 {
          pb.write_string(", ")
        }
        let pcid = eff_partition[i]
        let pspan = match over_ctx.query.column_meta(pcid) {
          Some(m) => m.span
          None => span
        }
        let r = match
          render_expr({ kind: ColumnRef(pcid), span: pspan, }, over_ctx) {
          Ok(v) => v
          Err(e) => return Err(e)
        }
        pb.write_string(r.sql)
      }
      parts.push(pb.to_string())
      overhead += 14 + eff_partition.length() * 2
    }
  }
  if !sort.is_empty() {
    if ctx.dialect == Redshift || ctx.dialect == Mssql {
      for cs in sort {
        let sspan = match over_ctx.query.column_meta(cs.column) {
          Some(m) => m.span
          None => span
        }
        if binding_expr_is_pure_constant(
            { kind: ColumnRef(cs.column), span: sspan, },
            over_ctx.bindings,
            [],
          ) {
          return Err(
            SqlError::new(
              UnsupportedFeature,
              "`\{ctx.dialect.as_str()}` window `ORDER BY` does not support constant expressions",
              sspan,
              hint="sort by a table column expression instead of a constant",
            ),
          )
        }
      }
    }
    if ctx.validate_only {
      for cs in sort {
        let sspan = match over_ctx.query.column_meta(cs.column) {
          Some(m) => m.span
          None => span
        }
        match
          render_expr({ kind: ColumnRef(cs.column), span: sspan, }, over_ctx) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
      }
    } else {
      let ob = StringBuilder()
      ob.write_string("ORDER BY ")
      for i in 0..<sort.length() {
        if i > 0 {
          ob.write_string(", ")
        }
        let cs = sort[i]
        let sspan = match over_ctx.query.column_meta(cs.column) {
          Some(m) => m.span
          None => span
        }
        let r = match
          render_expr({ kind: ColumnRef(cs.column), span: sspan, }, over_ctx) {
          Ok(v) => v
          Err(e) => return Err(e)
        }
        ob.write_string(r.sql)
        match cs.direction {
          Asc => ()
          Desc => ob.write_string(" DESC")
        }
      }
      parts.push(ob.to_string())
      overhead += 10 + sort.length() * 7
    }
  } else {
    match placeholder_order {
      Some(ph) if !ctx.validate_only => {
        let ob = "ORDER BY " + ph
        parts.push(ob)
        overhead += utf8_byte_len(ob) + 1
      }
      _ => ()
    }
  }
  match frame {
    None => ()
    Some(wf) => {
      let (start_val, start_sql) = match
        parse_window_frame_bound(wf.start, true) {
        Ok(p) => p
        Err(e) => return Err(e)
      }
      let (end_val, end_sql) = match parse_window_frame_bound(wf.end, false) {
        Ok(p) => p
        Err(e) => return Err(e)
      }
      match (start_val, end_val) {
        (Some(sv), Some(ev)) if sv > ev =>
          return Err(
            SqlError::new(
              InvalidIr,
              "invalid window frame range: start (\{sv}) must be <= end (\{ev})",
              span,
            ),
          )
        _ => ()
      }
      if wf.kind == Range {
        let start_nonzero = match start_val {
          Some(v) => v != 0L
          None => false
        }
        let end_nonzero = match end_val {
          Some(v) => v != 0L
          None => false
        }
        if (start_nonzero || end_nonzero) && sort.length() != 1 {
          return Err(
            SqlError::new(
              UnsupportedFeature,
              "`RANGE` window frame with numeric offset requires exactly 1 `ORDER BY` expression, got \{sort.length()}",
              span,
              hint="specify a single sort key in `window sort:<col>` or use `rows:`",
            ),
          )
        }
      }
      if !ctx.validate_only {
        let kw = match wf.kind {
          Rows => "ROWS"
          Range => "RANGE"
        }
        let frame_sql = kw + " BETWEEN " + start_sql + " AND " + end_sql
        overhead += 1 + utf8_byte_len(frame_sql)
        parts.push(frame_sql)
      }
    }
  }
  if ctx.validate_only {
    return Ok("")
  }
  let body = StringBuilder()
  for i in 0..<parts.length() {
    if i > 0 {
      body.write_char(' ')
    }
    body.write_string(parts[i])
  }
  match ctx.budget.charge_bytes(overhead, span) {
    Ok(_) => Ok("OVER (" + body.to_string() + ")")
    Err(e) => Err(e)
  }
}

///|
/// Render an atomic window `Compute(window: Some(win), is_aggregation: false)` as `<fn> OVER (...)`.
fn render_window_compute(
  comp : @rq.Compute,
  ctx : ExprRenderCtx,
) -> Result[RenderedExpr, SqlError] {
  if !ctx.allow_windows {
    return Err(
      SqlError::new(
        InvalidIr,
        "window computation cid \{comp.id} is not allowed in this SQL expression context",
        comp.span,
      ),
    )
  }
  match ctx.budget.charge_node(comp.span) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  if comp.is_aggregation {
    return Err(
      SqlError::new(
        InvalidIr,
        "window `Compute` cid \{comp.id} cannot also have `is_aggregation: true`",
        comp.span,
      ),
    )
  }
  let win = match comp.window {
    Some(w) => w
    None =>
      return Err(
        SqlError::new(
          InvalidIr,
          "expected `window: Some(...)` for window computation cid \{comp.id}",
          comp.span,
        ),
      )
  }
  let (name, args) = match comp.expr.kind {
    BuiltinCall(n, a) => (n, a)
    _ =>
      return Err(
        SqlError::new(
          InvalidIr,
          "window `Compute` expression must be an atomic `BuiltinCall`",
          comp.expr.span,
        ),
      )
  }
  let span = comp.expr.span
  if (
      name == "std.rank" || name == "std.rank_dense" || name == "std.row_number"
    ) &&
    args.length() > 1 {
    return Err(
      SqlError::new(
        InvalidIr,
        "`\{name}` expects at most 1 argument, got \{args.length()}",
        span,
      ),
    )
  }
  if win.sort.is_empty() && requires_window_order(ctx.dialect, name) {
    return Err(
      SqlError::new(
        UnsupportedFeature,
        "window function `\{name}` requires an explicit `ORDER BY` (`window sort:...`) in `\{ctx.dialect.as_str()}`",
        comp.span,
        hint="specify ordering via `window sort:<col> (...)`",
      ),
    )
  }
  if (name == "std.any" || name == "std.every") &&
    !supports_ordered_boolean_window(ctx.dialect) &&
    (!win.sort.is_empty() || win.frame is Some(_)) {
    return Err(
      SqlError::new(
        UnsupportedFeature,
        "window function `\{name}` does not support `ORDER BY` or explicit window frames in `\{ctx.dialect.as_str()}`",
        comp.span,
        hint="remove `sort:` / `rows:` / `range:` from the `window` clause or use an aggregate",
      ),
    )
  }
  let arg_ctx : ExprRenderCtx = {
    ..ctx,
    allow_aggregates: false,
    allow_windows: false,
    context: Scalar,
  }
  let fn_sql : String = match name {
    "std.row_number" | "std.rank" | "std.rank_dense" => {
      if win.frame is Some(_) {
        return Err(
          SqlError::new(
            InvalidIr,
            "window function `\{name}` does not support an explicit window frame",
            comp.span,
          ),
        )
      }
      if args is [arg] {
        // The PRQL argument is validation-only. Keep windows and aggregates
        // disabled here as well for callers that construct RQ directly.
        match validate_discarded_expr(arg, arg_ctx) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
      }
      if ctx.validate_only {
        ""
      } else {
        let sql_fn = match name {
          "std.row_number" => "ROW_NUMBER()"
          "std.rank" => "RANK()"
          _ => "DENSE_RANK()"
        }
        match ctx.budget.charge_bytes(utf8_byte_len(sql_fn), span) {
          Ok(_) => sql_fn
          Err(e) => return Err(e)
        }
      }
    }
    "std.lag" | "std.lead" => {
      if win.frame is Some(_) {
        return Err(
          SqlError::new(
            InvalidIr,
            "window function `\{name}` does not support an explicit window frame",
            comp.span,
          ),
        )
      }
      match args {
        [offset_expr, col_expr] => {
          let offset_val = match eval_const_int64(offset_expr) {
            Some(v) if v >= 0L => v
            Some(v) =>
              return Err(
                SqlError::new(
                  UnsupportedFeature,
                  "`\{name}` offset must be a non-negative integer constant, got \{v}",
                  offset_expr.span,
                  hint="use a non-negative integer offset (or switch between `lag` and `lead`)",
                ),
              )
            None =>
              return Err(
                SqlError::new(
                  UnsupportedFeature,
                  "`\{name}` offset must be a non-negative integer constant",
                  offset_expr.span,
                  hint="use a non-negative integer literal offset such as `lag 1 col`",
                ),
              )
          }
          let col_r = match render_expr(col_expr, arg_ctx) {
            Ok(v) => v
            Err(e) => return Err(e)
          }
          if ctx.validate_only {
            ""
          } else {
            let off_str = offset_val.to_string()
            match ctx.dialect {
              Clickhouse => {
                // ClickHouse `lagInFrame`/`leadInFrame` honor the window frame and default
                // non-Nullable out-of-frame rows to 0/'' unless wrapped in `toNullable(..., NULL)`.
                let sql_name = if name == "std.lag" {
                  "lagInFrame"
                } else {
                  "leadInFrame"
                }
                match
                  ctx.budget.charge_bytes(32 + utf8_byte_len(off_str), span) {
                  Ok(_) =>
                    sql_name +
                    "(toNullable(" +
                    col_r.sql +
                    "), " +
                    off_str +
                    ", NULL)"
                  Err(e) => return Err(e)
                }
              }
              _ => {
                let sql_name = if name == "std.lag" { "LAG" } else { "LEAD" }
                match
                  ctx.budget.charge_bytes(10 + utf8_byte_len(off_str), span) {
                  Ok(_) => sql_name + "(" + col_r.sql + ", " + off_str + ")"
                  Err(e) => return Err(e)
                }
              }
            }
          }
        }
        _ =>
          return Err(
            SqlError::new(
              InvalidIr,
              "`\{name}` expects 2 arguments `[offset, column]`, got \{args.length()}",
              span,
            ),
          )
      }
    }
    "std.first" =>
      match expect_1_func("FIRST_VALUE", name, args, span, arg_ctx) {
        Ok(r) => r.sql
        Err(e) => return Err(e)
      }
    "std.last" =>
      match expect_1_func("LAST_VALUE", name, args, span, arg_ctx) {
        Ok(r) => r.sql
        Err(e) => return Err(e)
      }
    "std.count" =>
      match args {
        [] =>
          if ctx.validate_only {
            ""
          } else {
            match ctx.budget.charge_bytes(8, span) {
              Ok(_) => "COUNT(*)"
              Err(e) => return Err(e)
            }
          }
        [x] =>
          // Matches `b5836c3` PRQL 0.13.14 `std.count` row-counting semantics:
          // validate `x` in `validate_only` mode so discarded bytes never allocate
          // temp SQL or inflate `max_output_bytes`, while keeping `remaining_nodes` checks.
          match validate_discarded_expr(x, arg_ctx) {
            Ok(_) =>
              if ctx.validate_only {
                ""
              } else {
                match ctx.budget.charge_bytes(8, span) {
                  Ok(_) => "COUNT(*)"
                  Err(e) => return Err(e)
                }
              }
            Err(e) => return Err(e)
          }
        _ =>
          return Err(
            SqlError::new(
              InvalidIr,
              "`std.count` expects 0 or 1 argument, got \{args.length()}",
              span,
            ),
          )
      }
    "std.sum" =>
      match expect_1_func("SUM", name, args, span, arg_ctx) {
        Ok(r) => r.sql
        Err(e) => return Err(e)
      }
    "std.average" =>
      match expect_1_func("AVG", name, args, span, arg_ctx) {
        Ok(r) => r.sql
        Err(e) => return Err(e)
      }
    "std.min" =>
      match expect_1_func("MIN", name, args, span, arg_ctx) {
        Ok(r) => r.sql
        Err(e) => return Err(e)
      }
    "std.max" =>
      match expect_1_func("MAX", name, args, span, arg_ctx) {
        Ok(r) => r.sql
        Err(e) => return Err(e)
      }
    "std.any" =>
      match args {
        [x] =>
          match ctx.dialect {
            Generic | Postgres | Duckdb | Ansi | Redshift | Glaredb =>
              match render_sql_func("BOOL_OR", [x], span, arg_ctx) {
                Ok(r) => r.sql
                Err(e) => return Err(e)
              }
            Bigquery =>
              match render_sql_func("LOGICAL_OR", [x], span, arg_ctx) {
                Ok(r) => r.sql
                Err(e) => return Err(e)
              }
            Snowflake =>
              match render_sql_func("BOOLOR_AGG", [x], span, arg_ctx) {
                Ok(r) => r.sql
                Err(e) => return Err(e)
              }
            Mssql | Oracle => {
              let is_direct_01 = match x.kind {
                Literal(Bool(_)) => true
                Cast(_, ty) if ctx.dialect == Oracle => {
                  let lt = ascii_to_lower(ty)
                  lt == "bool" || lt == "boolean"
                }
                _ => false
              }
              if is_direct_01 {
                let val_r = match render_expr(x, with_scalar_ctx(arg_ctx)) {
                  Ok(v) => v
                  Err(e) => return Err(e)
                }
                if ctx.validate_only {
                  ""
                } else {
                  match ctx.budget.charge_bytes(6, span) {
                    Ok(_) => "MAX(" + val_r.sql + ")"
                    Err(e) => return Err(e)
                  }
                }
              } else {
                let two_val = expr_is_two_valued_pred(x, ctx.dialect)
                let wrapped_ctx = match
                  enter_force_pred_as_scalar_ctx([x], two_val, span, arg_ctx) {
                  Ok(c) => c
                  Err(e) => return Err(e)
                }
                let pred_r = match
                  render_expr(x, with_predicate_ctx(wrapped_ctx)) {
                  Ok(v) => v
                  Err(e) => return Err(e)
                }
                if ctx.validate_only {
                  ""
                } else {
                  let wrapped = match
                    wrap_pred_as_scalar(pred_r, two_val, span, arg_ctx) {
                    Ok(w) => w
                    Err(e) => return Err(e)
                  }
                  match ctx.budget.charge_bytes(6, span) {
                    Ok(_) => "MAX(" + wrapped.sql + ")"
                    Err(e) => return Err(e)
                  }
                }
              }
            }
            Sqlite | Mysql | Clickhouse => {
              let r = match render_expr(x, arg_ctx) {
                Ok(v) => v
                Err(e) => return Err(e)
              }
              if ctx.validate_only {
                ""
              } else {
                let x_sql = if r.prec <= PREC_CMP {
                  "(" + r.sql + ")"
                } else {
                  r.sql
                }
                match ctx.budget.charge_bytes(14, span) {
                  Ok(_) => "MAX(" + x_sql + " <> 0)"
                  Err(e) => return Err(e)
                }
              }
            }
          }
        _ =>
          return Err(
            SqlError::new(
              InvalidIr,
              "`std.any` expects 1 argument, got \{args.length()}",
              span,
            ),
          )
      }
    "std.every" =>
      match args {
        [x] =>
          match ctx.dialect {
            Generic | Postgres | Duckdb | Ansi | Redshift | Glaredb =>
              match render_sql_func("BOOL_AND", [x], span, arg_ctx) {
                Ok(r) => r.sql
                Err(e) => return Err(e)
              }
            Bigquery =>
              match render_sql_func("LOGICAL_AND", [x], span, arg_ctx) {
                Ok(r) => r.sql
                Err(e) => return Err(e)
              }
            Snowflake =>
              match render_sql_func("BOOLAND_AGG", [x], span, arg_ctx) {
                Ok(r) => r.sql
                Err(e) => return Err(e)
              }
            Mssql | Oracle => {
              let is_direct_01 = match x.kind {
                Literal(Bool(_)) => true
                Cast(_, ty) if ctx.dialect == Oracle => {
                  let lt = ascii_to_lower(ty)
                  lt == "bool" || lt == "boolean"
                }
                _ => false
              }
              if is_direct_01 {
                let val_r = match render_expr(x, with_scalar_ctx(arg_ctx)) {
                  Ok(v) => v
                  Err(e) => return Err(e)
                }
                if ctx.validate_only {
                  ""
                } else {
                  match ctx.budget.charge_bytes(6, span) {
                    Ok(_) => "MIN(" + val_r.sql + ")"
                    Err(e) => return Err(e)
                  }
                }
              } else {
                let two_val = expr_is_two_valued_pred(x, ctx.dialect)
                let wrapped_ctx = match
                  enter_force_pred_as_scalar_ctx([x], two_val, span, arg_ctx) {
                  Ok(c) => c
                  Err(e) => return Err(e)
                }
                let pred_r = match
                  render_expr(x, with_predicate_ctx(wrapped_ctx)) {
                  Ok(v) => v
                  Err(e) => return Err(e)
                }
                if ctx.validate_only {
                  ""
                } else {
                  let wrapped = match
                    wrap_pred_as_scalar(pred_r, two_val, span, arg_ctx) {
                    Ok(w) => w
                    Err(e) => return Err(e)
                  }
                  match ctx.budget.charge_bytes(6, span) {
                    Ok(_) => "MIN(" + wrapped.sql + ")"
                    Err(e) => return Err(e)
                  }
                }
              }
            }
            Sqlite | Mysql | Clickhouse => {
              let r = match render_expr(x, arg_ctx) {
                Ok(v) => v
                Err(e) => return Err(e)
              }
              if ctx.validate_only {
                ""
              } else {
                let x_sql = if r.prec <= PREC_CMP {
                  "(" + r.sql + ")"
                } else {
                  r.sql
                }
                match ctx.budget.charge_bytes(14, span) {
                  Ok(_) => "MIN(" + x_sql + " <> 0)"
                  Err(e) => return Err(e)
                }
              }
            }
          }
        _ =>
          return Err(
            SqlError::new(
              InvalidIr,
              "`std.every` expects 1 argument, got \{args.length()}",
              span,
            ),
          )
      }
    "std.stddev" =>
      match ctx.dialect {
        Sqlite =>
          return Err(
            SqlError::new(
              UnsupportedFeature,
              "`std.stddev` is not supported in `sql.sqlite` (SQLite has no built-in STDDEV window function)",
              span,
              hint="use `sql.generic`",
            ),
          )
        Clickhouse =>
          match expect_1_func("stddevSamp", name, args, span, arg_ctx) {
            Ok(r) => r.sql
            Err(e) => return Err(e)
          }
        Mysql | Oracle | Redshift =>
          match expect_1_func("STDDEV_SAMP", name, args, span, arg_ctx) {
            Ok(r) => r.sql
            Err(e) => return Err(e)
          }
        Mssql =>
          match expect_1_func("STDEV", name, args, span, arg_ctx) {
            Ok(r) => r.sql
            Err(e) => return Err(e)
          }
        Generic | Postgres | Duckdb | Bigquery | Ansi | Snowflake | Glaredb =>
          match expect_1_func("STDDEV", name, args, span, arg_ctx) {
            Ok(r) => r.sql
            Err(e) => return Err(e)
          }
      }
    _ =>
      return Err(
        SqlError::new(
          UnsupportedFeature,
          "builtin function `\{name}` is not supported as a window function in SQL backend",
          span,
        ),
      )
  }
  let effective_frame : @rq.WindowFrame? = match (name, win.frame) {
    (
      "std.sum"
      | "std.min"
      | "std.max"
      | "std.average"
      | "std.count"
      | "std.stddev"
      | "std.any"
      | "std.every",
      None,
    ) if !win.sort.is_empty() =>
      // PRQL aggregate windows cover the whole partition by default. With
      // ORDER BY, SQL needs an explicit frame to avoid a running aggregate.
      Some({ kind: Rows, start: None, end: None, })
    ("std.lag" | "std.lead", _) if ctx.dialect == Clickhouse =>
      Some({ kind: Rows, start: None, end: None, })
    ("std.first", None) if ctx.dialect == Redshift && !win.sort.is_empty() =>
      // Amazon Redshift requires an explicit frame clause for `FIRST_VALUE` with `ORDER BY`;
      // `ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW` preserves first-in-partition semantics.
      Some({
        kind: Rows,
        start: None,
        end: Some({ kind: Literal(Int("0")), span: comp.span, }),
      })
    ("std.last", None) if ctx.dialect == Redshift && !win.sort.is_empty() =>
      return Err(
        SqlError::new(
          UnsupportedFeature,
          "`std.last` (`LAST_VALUE`) with `ORDER BY` and no explicit window frame is not safely supported in `sql.redshift` (Redshift requires an explicit frame and does not support SQL `RANGE` peer semantics)",
          comp.span,
          hint="enable `SemanticPolicy.first_last_explicit_frames` with an explicit `window rows:...` frame, or reverse the sort order and use `first`",
        ),
      )
    _ => win.frame
  }
  let ph_order = if win.sort.is_empty() {
    unsorted_ranking_placeholder_order(ctx.dialect, name)
  } else {
    None
  }
  let over_sql = match
    render_over_clause(
      win.partition,
      win.sort,
      effective_frame,
      comp.span,
      ctx,
      placeholder_order=ph_order,
    ) {
    Ok(s) => s
    Err(e) => return Err(e)
  }
  if ctx.validate_only {
    Ok(atom_expr("0"))
  } else {
    Ok(atom_expr(fn_sql + " " + over_sql))
  }
}

///|
fn expect_1_func(
  sql_name : String,
  prql_name : String,
  args : Array[@rq.Expr],
  span : @syntax.Span,
  ctx : ExprRenderCtx,
) -> Result[RenderedExpr, SqlError] {
  match args {
    [a] =>
      match render_sql_func(sql_name, [a], span, with_scalar_ctx(ctx)) {
        Ok(r) => finish_scalar_expr(r, span, ctx)
        Err(e) => Err(e)
      }
    _ =>
      Err(
        SqlError::new(
          InvalidIr,
          "`\{prql_name}` expects 1 argument, got \{args.length()}",
          span,
        ),
      )
  }
}

///|
fn generic_only_math_1(
  sql_name : String,
  prql_name : String,
  args : Array[@rq.Expr],
  span : @syntax.Span,
  ctx : ExprRenderCtx,
) -> Result[RenderedExpr, SqlError] {
  match ctx.dialect {
    Sqlite if ctx.policy.sqlite_profile == Minimal =>
      Err(
        SqlError::new(
          UnsupportedFeature,
          "`\{prql_name}` is not supported in `sql.sqlite` under `SqliteProfile::Minimal`",
          span,
          hint="use `SqliteProfile::MathExtensions` (default) for SQLite builds with SQLITE_ENABLE_MATH_FUNCTIONS",
        ),
      )
    _ => expect_1_func(sql_name, prql_name, args, span, ctx)
  }
}

///|
fn render_case(
  branches : Array[(@rq.Expr, @rq.Expr)],
  otherwise : @rq.Expr?,
  span : @syntax.Span,
  ctx : ExprRenderCtx,
) -> Result[RenderedExpr, SqlError] {
  if branches.is_empty() {
    return match otherwise {
      Some(o) => render_expr(o, ctx)
      None =>
        Err(
          SqlError::new(
            InvalidIr,
            "`Case` expression has neither branches nor an `otherwise` default",
            span,
          ),
        )
    }
  }
  let case_ctx = match enter_case_ctx(ctx, span) {
    Ok(c) => c
    Err(e) => return Err(e)
  }
  let pred_ctx = with_predicate_ctx(case_ctx)
  let scalar_ctx = with_scalar_ctx(case_ctx)
  if ctx.validate_only {
    for br in branches {
      let (cond, val) = br
      match render_expr(cond, pred_ctx) {
        Ok(_) => ()
        Err(e) => return Err(e)
      }
      match render_expr(val, scalar_ctx) {
        Ok(_) => ()
        Err(e) => return Err(e)
      }
    }
    match otherwise {
      Some(o) =>
        match render_expr(o, scalar_ctx) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
      None => ()
    }
    return Ok(atom_expr("0"))
  }
  let sb = StringBuilder()
  sb.write_string("CASE")
  for br in branches {
    let (cond, val) = br
    let cond_r = match render_expr(cond, pred_ctx) {
      Ok(v) => v
      Err(e) => return Err(e)
    }
    let val_r = match render_expr(val, scalar_ctx) {
      Ok(v) => v
      Err(e) => return Err(e)
    }
    sb.write_string(" WHEN ")
    sb.write_string(cond_r.sql)
    sb.write_string(" THEN ")
    sb.write_string(val_r.sql)
  }
  match otherwise {
    Some(o) => {
      let o_r = match render_expr(o, scalar_ctx) {
        Ok(v) => v
        Err(e) => return Err(e)
      }
      sb.write_string(" ELSE ")
      sb.write_string(o_r.sql)
    }
    None => ()
  }
  sb.write_string(" END")
  match ctx.budget.charge_bytes(16 + branches.length() * 14, span) {
    Ok(_) => finish_scalar_expr(atom_expr(sb.to_string()), span, ctx)
    Err(e) => Err(e)
  }
}

///|
fn render_sstring_parts(
  parts : Array[@rq.InterpolatePart],
  span : @syntax.Span,
  ctx : ExprRenderCtx,
) -> Result[String, SqlError] {
  let scalar_ctx = with_scalar_ctx(ctx)
  let sb = StringBuilder()
  for p in parts {
    match p {
      Literal(s) => {
        if contains_nul(s) {
          return Err(
            SqlError::new(
              UnsupportedExpression,
              "s-string cannot contain NUL byte (\\u0000)",
              span,
            ),
          )
        }
        sb.write_string(s)
        match ctx.budget.charge_bytes(utf8_byte_len(s), span) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
      }
      Expr(e, Some(fmt)) => {
        if ctx.policy.reject_format_specifiers {
          return Err(
            SqlError::new(
              UnsupportedFeature,
              "format specifier `:\{fmt}` in s-string interpolation is not supported",
              e.span,
            ),
          )
        }
        let r = match render_expr(e, scalar_ctx) {
          Ok(v) => v
          Err(err) => return Err(err)
        }
        sb.write_string(r.sql)
      }
      Expr(e, None) => {
        let r = match render_expr(e, scalar_ctx) {
          Ok(v) => v
          Err(err) => return Err(err)
        }
        sb.write_string(r.sql)
      }
    }
  }
  Ok(sb.to_string())
}

///|
fn render_sstring_expr(
  parts : Array[@rq.InterpolatePart],
  span : @syntax.Span,
  ctx : ExprRenderCtx,
) -> Result[RenderedExpr, SqlError] {
  let scalar_ctx = with_scalar_ctx(ctx)
  if ctx.validate_only {
    let mut has_non_ws = false
    for p in parts {
      match p {
        Literal(s) => {
          if contains_nul(s) {
            return Err(
              SqlError::new(
                UnsupportedExpression,
                "s-string cannot contain NUL byte (\\u0000)",
                span,
              ),
            )
          }
          if !trim_ascii_ws(s).is_empty() {
            has_non_ws = true
          }
        }
        Expr(e, Some(fmt)) => {
          if ctx.policy.reject_format_specifiers {
            return Err(
              SqlError::new(
                UnsupportedFeature,
                "format specifier `:\{fmt}` in s-string interpolation is not supported",
                e.span,
              ),
            )
          }
          match render_expr(e, scalar_ctx) {
            Ok(_) => ()
            Err(err) => return Err(err)
          }
          has_non_ws = true
        }
        Expr(e, None) => {
          match render_expr(e, scalar_ctx) {
            Ok(_) => ()
            Err(err) => return Err(err)
          }
          has_non_ws = true
        }
      }
    }
    if !has_non_ws {
      return Err(SqlError::new(InvalidIr, "empty s-string expression", span))
    }
    return Ok(atom_expr("0"))
  }
  let sql = match render_sstring_parts(parts, span, ctx) {
    Ok(s) => s
    Err(e) => return Err(e)
  }
  let trimmed = trim_ascii_ws(sql)
  if trimmed.is_empty() {
    return Err(SqlError::new(InvalidIr, "empty s-string expression", span))
  }
  let mut first_ch : Char = ' '
  for ch in trimmed {
    first_ch = ch
    break
  }
  Ok({
    sql,
    prec: PREC_SSTRING,
    starts_with_minus: first_ch == '-',
    starts_with_plus: first_ch == '+',
  })
}

///|
fn render_fstring_expr(
  parts : Array[@rq.InterpolatePart],
  span : @syntax.Span,
  ctx : ExprRenderCtx,
) -> Result[RenderedExpr, SqlError] {
  let scalar_ctx = with_scalar_ctx(ctx)
  if ctx.validate_only {
    for p in parts {
      match p {
        Literal(s) =>
          if ctx.dialect != Sqlite && contains_nul(s) {
            return Err(
              SqlError::new(
                UnsupportedExpression,
                "string literal containing NUL byte (\\u0000) is not supported in `\{ctx.dialect.as_str()}`",
                span,
                hint="use `sql.sqlite` or remove NUL bytes from string literals",
              ),
            )
          }
        Expr(e, Some(fmt)) => {
          if ctx.policy.reject_format_specifiers {
            return Err(
              SqlError::new(
                UnsupportedFeature,
                "format specifier `:\{fmt}` in f-string interpolation is not supported",
                e.span,
              ),
            )
          }
          match render_expr(e, scalar_ctx) {
            Ok(_) => ()
            Err(err) => return Err(err)
          }
        }
        Expr(e, None) =>
          match render_expr(e, scalar_ctx) {
            Ok(_) => ()
            Err(err) => return Err(err)
          }
      }
    }
    return Ok(atom_expr("0"))
  }
  let pieces : Array[RenderedExpr] = []
  for p in parts {
    match p {
      Literal(s) =>
        if !s.is_empty() {
          match quote_string_literal(s, ctx.dialect, span) {
            Ok((sql, is_concat)) => {
              match ctx.budget.charge_bytes(utf8_byte_len(sql), span) {
                Ok(_) => ()
                Err(e) => return Err(e)
              }
              if is_concat {
                pieces.push({
                  sql,
                  prec: PREC_CONCAT,
                  starts_with_minus: false,
                  starts_with_plus: false,
                })
              } else {
                pieces.push(atom_expr(sql))
              }
            }
            Err(e) => return Err(e)
          }
        }
      Expr(e, Some(fmt)) => {
        if ctx.policy.reject_format_specifiers {
          return Err(
            SqlError::new(
              UnsupportedFeature,
              "format specifier `:\{fmt}` in f-string interpolation is not supported",
              e.span,
            ),
          )
        }
        let r = match render_expr(e, scalar_ctx) {
          Ok(v) => v
          Err(err) => return Err(err)
        }
        pieces.push(r)
      }
      Expr(e, None) => {
        let r = match render_expr(e, scalar_ctx) {
          Ok(v) => v
          Err(err) => return Err(err)
        }
        pieces.push(r)
      }
    }
  }
  join_concat_pieces(pieces, span, ctx)
}

///|
/// Compiled SQL `LIMIT` / `OFFSET` clause derived from a 1-based inclusive `@rq.Take`.
priv enum LimitClause {
  /// `take 1..` (all rows from row 1 onward; omit redundant `LIMIT`/`OFFSET`).
  NoOp
  /// Static `(limit, offset)` pair (`None` = omitted).
  Static(Int64?, Int64?)
  /// Parameterized `take $n` -> `LIMIT $n`.
  ParamLimit(String)
}

///|
/// Compose two row slices over the same ordering. Return None when their
/// offsets cannot be combined into a single SQL LIMIT/OFFSET.
fn combine_take_clauses(
  first : LimitClause,
  second : LimitClause,
) -> LimitClause? {
  guard first is Static(first_limit, first_offset) else { return None }
  if second is NoOp {
    return Some(first)
  }
  guard second is Static(second_limit, second_offset) else { return None }
  let start = first_offset.unwrap_or(0L)
  let skip = second_offset.unwrap_or(0L)
  let limit = match first_limit {
    Some(n) => {
      let remaining = (n - skip).max(0L)
      Some(second_limit.unwrap_or(remaining).min(remaining))
    }
    None => second_limit
  }
  if limit == Some(0L) {
    return Some(Static(limit, None))
  }
  if start > 9223372036854775807L - skip {
    return None
  }
  let offset = start + skip
  Some(Static(limit, if offset == 0L { None } else { Some(offset) }))
}

///|
/// Validate and evaluate a 1-based inclusive `@rq.Take` into a `LimitClause`,
/// guarding against `Int64` overflow (`take 1..INT64_MAX` handled without subtraction).
fn eval_take_clause(
  take : @rq.Take,
  dialect : Dialect,
  span : @syntax.Span,
) -> Result[LimitClause, SqlError] {
  if !take.partition.is_empty() {
    return Err(
      SqlError::new(
        UnsupportedFeature,
        "partitioned `take` (top-N per group) is not supported yet in SQL backend",
        span,
      ),
    )
  }
  match (take.range_start, take.range_end) {
    (None, None) =>
      Err(
        SqlError::new(
          InvalidTakeRange,
          "unbounded `take` range `..` is invalid",
          span,
        ),
      )
    (None, Some(end_expr)) =>
      match end_expr.kind {
        Param(name) =>
          match validate_param_name(name, dialect, end_expr.span) {
            Ok(p) => Ok(ParamLimit(p))
            Err(e) => Err(e)
          }
        _ =>
          match eval_const_int64(end_expr) {
            Some(n) if n >= 0L => Ok(Static(Some(n), None))
            Some(n) =>
              Err(
                SqlError::new(
                  InvalidTakeRange,
                  "`take` count cannot be negative, got \{n}",
                  end_expr.span,
                ),
              )
            None =>
              Err(
                SqlError::new(
                  UnsupportedFeature,
                  "non-static `take` end bound is not supported in SQL codegen",
                  end_expr.span,
                ),
              )
          }
      }
    (Some(start_expr), None) =>
      match start_expr.kind {
        Param(_) =>
          Err(
            SqlError::new(
              UnsupportedFeature,
              "parameterized `take` start offset is not supported in SQL codegen",
              start_expr.span,
            ),
          )
        _ =>
          match eval_const_int64(start_expr) {
            Some(1L) => Ok(NoOp)
            Some(s) if s >= 2L =>
              match dialect {
                Bigquery =>
                  Err(
                    SqlError::new(
                      UnsupportedFeature,
                      "open-ended `take \{s}..` (OFFSET without LIMIT) is not supported in `sql.bigquery`",
                      span,
                      hint="specify an explicit upper bound such as `take \{s}..1000`",
                    ),
                  )
                _ => Ok(Static(None, Some(s - 1L)))
              }
            Some(s) =>
              Err(
                SqlError::new(
                  InvalidTakeRange,
                  "`take` range start must be >= 1 (1-based inclusive), got \{s}",
                  start_expr.span,
                ),
              )
            None =>
              Err(
                SqlError::new(
                  UnsupportedFeature,
                  "non-static `take` start bound is not supported in SQL codegen",
                  start_expr.span,
                ),
              )
          }
      }
    (Some(start_expr), Some(end_expr)) => {
      match (start_expr.kind, end_expr.kind) {
        (Param(_), _) | (_, Param(_)) =>
          return Err(
            SqlError::new(
              UnsupportedFeature,
              "parameterized `take` range bounds `start..end` are not supported in SQL codegen",
              span,
            ),
          )
        _ => ()
      }
      let start_val = match eval_const_int64(start_expr) {
        Some(s) if s >= 1L => s
        Some(s) =>
          return Err(
            SqlError::new(
              InvalidTakeRange,
              "`take` range start must be >= 1 (1-based inclusive), got \{s}",
              start_expr.span,
            ),
          )
        None =>
          return Err(
            SqlError::new(
              UnsupportedFeature,
              "non-static `take` start bound is not supported in SQL codegen",
              start_expr.span,
            ),
          )
      }
      let end_val = match eval_const_int64(end_expr) {
        Some(e) if e >= 0L => e
        Some(e) =>
          return Err(
            SqlError::new(
              InvalidTakeRange,
              "`take` range end cannot be negative, got \{e}",
              end_expr.span,
            ),
          )
        None =>
          return Err(
            SqlError::new(
              UnsupportedFeature,
              "non-static `take` end bound is not supported in SQL codegen",
              end_expr.span,
            ),
          )
      }
      if start_val > end_val {
        return Err(
          SqlError::new(
            InvalidTakeRange,
            "invalid `take` range: start (\{start_val}) must be <= end (\{end_val})",
            span,
          ),
        )
      }
      if start_val == 1L {
        // Avoids `(end - start) + 1` overflow when `end == INT64_MAX` and omits redundant OFFSET 0.
        return Ok(Static(Some(end_val), None))
      }
      let diff = end_val - start_val
      if diff == 9223372036854775807L {
        return Err(
          SqlError::new(
            InvalidTakeRange,
            "`take` range span overflows 64-bit integer limit",
            span,
          ),
        )
      }
      Ok(Static(Some(diff + 1L), Some(start_val - 1L)))
    }
  }
}

///|
/// Compile a `LimitClause` into a structured `SqlPagination` for `dialect`
/// (`TOP (N)` / `OFFSET..FETCH` on MSSQL, ANSI/Oracle `OFFSET..FETCH`, Snowflake `LIMIT NULL OFFSET M`, etc.).
fn plan_pagination(clause : LimitClause, dialect : Dialect) -> SqlPagination {
  match clause {
    NoOp | Static(None, None) => NoPagination
    ParamLimit(p) =>
      match dialect {
        Mssql => Top(p)
        Ansi | Oracle =>
          OffsetFetch(None, Some("FETCH FIRST " + p + " ROWS ONLY"), false)
        _ => Trailing("LIMIT " + p)
      }
    Static(Some(lim), None) =>
      match dialect {
        Mssql => Top(lim.to_string())
        Ansi | Oracle =>
          OffsetFetch(
            None,
            Some("FETCH FIRST " + lim.to_string() + " ROWS ONLY"),
            false,
          )
        _ => Trailing("LIMIT " + lim.to_string())
      }
    Static(Some(lim), Some(off)) =>
      match dialect {
        Mssql =>
          OffsetFetch(
            Some("OFFSET " + off.to_string() + " ROWS"),
            Some("FETCH NEXT " + lim.to_string() + " ROWS ONLY"),
            true,
          )
        Ansi | Oracle =>
          OffsetFetch(
            Some("OFFSET " + off.to_string() + " ROWS"),
            Some("FETCH NEXT " + lim.to_string() + " ROWS ONLY"),
            false,
          )
        _ => Trailing("LIMIT " + lim.to_string() + " OFFSET " + off.to_string())
      }
    Static(None, Some(off)) =>
      match dialect {
        Sqlite => Trailing("LIMIT -1 OFFSET " + off.to_string())
        Mysql | Clickhouse =>
          Trailing("LIMIT 18446744073709551615 OFFSET " + off.to_string())
        Snowflake => Trailing("LIMIT NULL OFFSET " + off.to_string())
        Mssql =>
          OffsetFetch(Some("OFFSET " + off.to_string() + " ROWS"), None, true)
        Ansi | Oracle =>
          OffsetFetch(Some("OFFSET " + off.to_string() + " ROWS"), None, false)
        Generic | Postgres | Duckdb | Bigquery | Redshift | Glaredb =>
          Trailing("OFFSET " + off.to_string())
      }
  }
}

///|
/// Compiled 1-based inclusive row-number filter derived directly from a partitioned `@rq.Take`
/// without converting through `LIMIT`/`OFFSET` (immune to `INT64_MAX` overflow).
priv enum PartitionTakeRange {
  /// `take 0` / `take ..0` -> `_expr_k <= 0`
  Empty
  /// `take N` / `take 1..N` (`N >= 1`) -> `_expr_k <= N`
  AtMost(Int64)
  /// `take start..end` (`start >= 2`, `end >= start`) -> `_expr_k = start` or `_expr_k BETWEEN start AND end`
  Between(Int64, Int64)
  /// `take 1..` -> all rows retained
  NoOp
  /// `take start..` (`start >= 2`) -> `_expr_k >= start`
  AtLeast(Int64)
  /// `take $param` -> `_expr_k <= $param` (raw parameter name without leading `$`)
  AtMostParam(String)
}

///|
/// Validate and evaluate a 1-based inclusive partitioned `@rq.Take` directly into a `PartitionTakeRange`.
fn eval_partition_take_range(
  take : @rq.Take,
  dialect : Dialect,
  span : @syntax.Span,
) -> Result[PartitionTakeRange, SqlError] {
  match (take.range_start, take.range_end) {
    (None, None) =>
      Err(
        SqlError::new(
          InvalidTakeRange,
          "unbounded `take` range `..` is invalid",
          span,
        ),
      )
    (None, Some(end_expr)) =>
      match end_expr.kind {
        Param(name) =>
          match validate_param_name(name, dialect, end_expr.span) {
            Ok(_) => Ok(AtMostParam(name))
            Err(e) => Err(e)
          }
        _ =>
          match eval_const_int64(end_expr) {
            Some(0L) => Ok(Empty)
            Some(n) if n > 0L => Ok(AtMost(n))
            Some(n) =>
              Err(
                SqlError::new(
                  InvalidTakeRange,
                  "`take` count cannot be negative, got \{n}",
                  end_expr.span,
                ),
              )
            None =>
              Err(
                SqlError::new(
                  UnsupportedFeature,
                  "non-static `take` end bound is not supported in SQL codegen",
                  end_expr.span,
                ),
              )
          }
      }
    (Some(start_expr), None) =>
      match start_expr.kind {
        Param(_) =>
          Err(
            SqlError::new(
              UnsupportedFeature,
              "parameterized `take` start offset is not supported in SQL codegen",
              start_expr.span,
            ),
          )
        _ =>
          match eval_const_int64(start_expr) {
            Some(1L) => Ok(NoOp)
            Some(s) if s >= 2L => Ok(AtLeast(s))
            Some(s) =>
              Err(
                SqlError::new(
                  InvalidTakeRange,
                  "`take` range start must be >= 1 (1-based inclusive), got \{s}",
                  start_expr.span,
                ),
              )
            None =>
              Err(
                SqlError::new(
                  UnsupportedFeature,
                  "non-static `take` start bound is not supported in SQL codegen",
                  start_expr.span,
                ),
              )
          }
      }
    (Some(start_expr), Some(end_expr)) => {
      match (start_expr.kind, end_expr.kind) {
        (Param(_), _) | (_, Param(_)) =>
          return Err(
            SqlError::new(
              UnsupportedFeature,
              "parameterized `take` range bounds `start..end` are not supported in SQL codegen",
              span,
            ),
          )
        _ => ()
      }
      let start_val = match eval_const_int64(start_expr) {
        Some(s) if s >= 1L => s
        Some(s) =>
          return Err(
            SqlError::new(
              InvalidTakeRange,
              "`take` range start must be >= 1 (1-based inclusive), got \{s}",
              start_expr.span,
            ),
          )
        None =>
          return Err(
            SqlError::new(
              UnsupportedFeature,
              "non-static `take` start bound is not supported in SQL codegen",
              start_expr.span,
            ),
          )
      }
      let end_val = match eval_const_int64(end_expr) {
        Some(e) if e >= 0L => e
        Some(e) =>
          return Err(
            SqlError::new(
              InvalidTakeRange,
              "`take` range end cannot be negative, got \{e}",
              end_expr.span,
            ),
          )
        None =>
          return Err(
            SqlError::new(
              UnsupportedFeature,
              "non-static `take` end bound is not supported in SQL codegen",
              end_expr.span,
            ),
          )
      }
      if start_val > end_val {
        return Err(
          SqlError::new(
            InvalidTakeRange,
            "invalid `take` range: start (\{start_val}) must be <= end (\{end_val})",
            span,
          ),
        )
      }
      if start_val == 1L {
        Ok(AtMost(end_val))
      } else {
        Ok(Between(start_val, end_val))
      }
    }
  }
}

///|
/// Build a standard `@rq.Expr` predicate on synthetic `rank_cid` for a non-`NoOp` `PartitionTakeRange`.
/// On SQLite, `AtMostParam(name)` pairs with the CTE `LIMIT` integer-validation guard and
/// coerces lossless numeric text/real values (`"1"`, `"1.0"`, `"1e1"`, `1.0`) via
/// `CAST($n + 0 AS INTEGER)` so row-number comparison matches `LIMIT $n` storage-class semantics.
fn build_partition_take_pred(
  rank_cid : Int32,
  range : PartitionTakeRange,
  dialect : Dialect,
  span : @syntax.Span,
) -> @rq.Expr {
  let rank_ref : @rq.Expr = { kind: ColumnRef(rank_cid), span, }
  let int_lit = fn(v : Int64) -> @rq.Expr {
    { kind: Literal(Int(v.to_string())), span, }
  }
  match range {
    Empty => { kind: Binary(Lte, rank_ref, int_lit(0L)), span, }
    AtMost(n) => { kind: Binary(Lte, rank_ref, int_lit(n)), span, }
    Between(lo, hi) =>
      if lo == hi {
        { kind: Binary(Eq, rank_ref, int_lit(lo)), span, }
      } else {
        {
          kind: BuiltinCall("std.in", [
            rank_ref,
            { kind: Range(Some(int_lit(lo)), Some(int_lit(hi))), span, },
          ]),
          span,
        }
      }
    AtLeast(lo) => { kind: Binary(Gte, rank_ref, int_lit(lo)), span, }
    AtMostParam(name) =>
      match dialect {
        Sqlite =>
          {
            kind: Binary(Lte, rank_ref, {
              kind: Cast(
                {
                  kind: Binary(Add, { kind: Param(name), span, }, int_lit(0L)),
                  span,
                },
                "int",
              ),
              span,
            }),
            span,
          }
        Generic
        | Postgres
        | Mysql
        | Duckdb
        | Clickhouse
        | Bigquery
        | Ansi
        | Mssql
        | Snowflake
        | Redshift
        | Glaredb
        | Oracle =>
          { kind: Binary(Lte, rank_ref, { kind: Param(name), span, }), span, }
      }
    NoOp => { kind: Binary(Gte, rank_ref, int_lit(1L)), span, }
  }
}
