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
    _ if name.has_prefix("std.text.") =>
      render_text_builtin(name, args, span, ctx, scalar_ctx)
    _ if name.has_prefix("std.math.") =>
      render_math_builtin(name, args, span, ctx, scalar_ctx)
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
                    // Defensive dispatch for direct-IR `@rq.Expr::Cast(_, "datetime")`
                    // (`map_cast_type` does not expose bare `datetime` from PRQL syntax).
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
