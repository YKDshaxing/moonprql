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
