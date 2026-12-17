///|
fn render_text_builtin(
  name : String,
  args : Array[@rq.Expr],
  span : @syntax.Span,
  ctx : ExprRenderCtx,
  scalar_ctx : ExprRenderCtx,
) -> Result[RenderedExpr, SqlError] {
  match name {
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
            Generic | Ansi | Mysql | Mssql | Oracle | Redshift =>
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
            Generic | Ansi | Oracle =>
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
            Postgres | Mysql | Mssql | Redshift | Glaredb =>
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
            Sqlite =>
              match suffix.kind {
                Literal(String(_)) | Literal(RawString(_)) => ()
                _ =>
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
