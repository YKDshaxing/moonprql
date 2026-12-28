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
      Expr(e, format) => {
        if format is Some(fmt) && ctx.policy.reject_format_specifiers {
          return Err(
            SqlError::new(
              UnsupportedFeature,
              "format specifier :\{fmt} in s-string interpolation is not supported",
              e.span,
            ),
          )
        }
        let r = match render_expr(e, scalar_ctx) {
          Ok(v) => v
          Err(err) => return Err(err)
        }
        // The surrounding SQL is opaque. Each PRQL hole must bind as one
        // operand, including signed expressions adjacent to a literal minus.
        if r.prec < PREC_ATOM || r.starts_with_minus || r.starts_with_plus {
          match ctx.budget.charge_bytes(2, e.span) {
            Ok(_) => ()
            Err(err) => return Err(err)
          }
          sb.write_string("(")
          sb.write_string(r.sql)
          sb.write_string(")")
        } else {
          sb.write_string(r.sql)
        }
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
