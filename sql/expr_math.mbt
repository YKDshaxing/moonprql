///|
fn render_math_builtin(
  name : String,
  args : Array[@rq.Expr],
  span : @syntax.Span,
  ctx : ExprRenderCtx,
  scalar_ctx : ExprRenderCtx,
) -> Result[RenderedExpr, SqlError] {
  match name {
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
