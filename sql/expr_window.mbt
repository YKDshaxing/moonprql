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
