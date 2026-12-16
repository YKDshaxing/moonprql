///|
/// Build a `SELECT v1 AS c1, ... UNION ALL SELECT ...` body from `RelationKind::Literal`,
/// returning both the `SqlBody` and the case-insensitively deduplicated physical column names
/// used when `in_cte == true`.
fn Planner::build_literal_union_all_with_names(
  self : Planner,
  col_names : Array[String],
  rows : Array[Array[@rq.Expr]],
  in_cte : Bool,
  span : @syntax.Span,
) -> Result[(SqlBody, Array[String]), SqlError] {
  if col_names.is_empty() {
    return Err(
      SqlError::new(
        InvalidIr,
        "inline table literal must have at least one column",
        span,
      ),
    )
  }
  let phys_names : Array[String] = []
  let quoted_cols : Array[String] = []
  let wrap_col_plus : Array[Bool] = []
  let check_mixed = self.dialect == Sqlite && in_cte && rows.length() > 1
  let reserved = if in_cte {
    self.collect_reserved_internal_names()
  } else {
    Map([])
  }
  let used_names : Map[String, Bool] = Map([])
  for col_idx in 0..<col_names.length() {
    let cname = col_names[col_idx]
    let phys_name = if in_cte {
      if !cname.is_empty() && !used_names.contains(ascii_to_lower(cname)) {
        used_names.set(ascii_to_lower(cname), true)
        cname
      } else {
        self.alloc_internal_col_name(used_names, reserved)
      }
    } else {
      cname
    }
    phys_names.push(phys_name)
    match self.quote_ident(phys_name, span) {
      Ok(q) => quoted_cols.push(q)
      Err(e) => return Err(e)
    }
    if check_mixed {
      let (_, _, _, is_mixed) = literal_col_info(rows, col_idx)
      wrap_col_plus.push(is_mixed)
    } else {
      wrap_col_plus.push(false)
    }
  }
  if rows.is_empty() {
    let items : Array[SqlSelectItem] = []
    for col_idx in 0..<quoted_cols.length() {
      match
        self.budget.charge_bytes(utf8_byte_len(quoted_cols[col_idx]) + 10, span) {
        Ok(_) => ()
        Err(e) => return Err(e)
      }
      items.push(Expr("NULL", Some(quoted_cols[col_idx])))
    }
    let (from_sql, wheres_sql, pagination) : (
      String?,
      Array[String],
      SqlPagination,
    ) = match self.dialect {
      Mysql => (Some("DUAL"), ["FALSE"], NoPagination)
      Oracle => (Some("DUAL"), ["1 = 0"], NoPagination)
      Mssql => (None, ["1 = 0"], NoPagination)
      Bigquery => (None, [], Trailing("LIMIT 0"))
      Sqlite
      | Postgres
      | Duckdb
      | Clickhouse
      | Generic
      | Ansi
      | Snowflake
      | Redshift
      | Glaredb => (None, ["FALSE"], NoPagination)
    }
    return Ok(
      (
        Select({
          distinct_on: [],
          items,
          from: from_sql,
          joins: [],
          wheres: wheres_sql,
          group_by: [],
          havings: [],
          qualifies: [],
          order_by: [],
          pagination,
        }),
        phys_names,
      ),
    )
  }
  let empty_ctx : ExprRenderCtx = {
    query: self.query,
    dialect: self.dialect,
    policy: self.policy,
    bindings: Map([]),
    qualify_source_cols: false,
    allow_aggregates: false,
    allow_windows: false,
    order_by_aliases: None,
    order_by_has_wildcard: false,
    expanding_cids: [],
    known_float_cids: self.known_float_cids,
    sstring_source_cids: self.sstring_source_cids,
    non_numeric_cids: self.non_numeric_cids,
    case_depth: 0,
    context: Scalar,
    validate_only: false,
    budget: self.budget,
  }
  let selects : Array[SqlSelect] = []
  for row_idx in 0..<rows.length() {
    let row = rows[row_idx]
    if row.length() != col_names.length() {
      return Err(
        SqlError::new(
          InvalidIr,
          "inline table literal row \{row_idx} has \{row.length()} value(s), expected \{col_names.length()}",
          span,
        ),
      )
    }
    let items : Array[SqlSelectItem] = []
    for col_idx in 0..<row.length() {
      let rendered = match render_expr(row[col_idx], empty_ctx) {
        Ok(r) => r
        Err(e) => return Err(e)
      }
      let expr_sql = if wrap_col_plus[col_idx] {
        match self.budget.charge_bytes(3, span) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
        "+(" + rendered.sql + ")"
      } else {
        rendered.sql
      }
      let alias_opt : String? = if row_idx == 0 {
        Some(quoted_cols[col_idx])
      } else {
        None
      }
      items.push(Expr(expr_sql, alias_opt))
    }
    selects.push({
      distinct_on: [],
      items,
      from: if self.dialect == Oracle {
        Some("DUAL")
      } else {
        None
      },
      joins: [],
      wheres: [],
      group_by: [],
      havings: [],
      qualifies: [],
      order_by: [],
      pagination: NoPagination,
    })
  }
  let body : SqlBody = if selects.length() == 1 {
    Select(selects[0])
  } else {
    UnionAll(selects)
  }
  Ok((body, phys_names))
}

///|
/// Build a `SELECT v1 AS c1, ... UNION ALL SELECT ...` body from `RelationKind::Literal`.
fn Planner::build_literal_union_all(
  self : Planner,
  col_names : Array[String],
  rows : Array[Array[@rq.Expr]],
  in_cte : Bool,
  span : @syntax.Span,
) -> Result[SqlBody, SqlError] {
  match self.build_literal_union_all_with_names(col_names, rows, in_cte, span) {
    Ok((body, _)) => Ok(body)
    Err(e) => Err(e)
  }
}

///|
/// Render a structured `std.read_csv` / `std.read_parquet` / `std.read_json` relation
/// encoded inside `RelationKind::SString([Expr(BuiltinCall(...), None)])`.
/// Re-validates all arguments (including for hand-constructed RQ IR) and escapes paths
/// strictly via target-dialect string quoting.
fn Planner::build_read_file_body(
  self : Planner,
  name : String,
  args : Array[@rq.Expr],
  span : @syntax.Span,
) -> Result[SqlBody, SqlError] {
  let validate_path = fn(arg : @rq.Expr) -> Result[String, SqlError] {
    match arg.kind {
      Literal(String(path)) | Literal(RawString(path)) => {
        if path.is_empty() {
          return Err(
            SqlError::new(InvalidIr, "`\{name}` path cannot be empty", arg.span),
          )
        }
        if contains_nul(path) {
          return Err(
            SqlError::new(
              UnsupportedExpression,
              "`\{name}` path cannot contain NUL byte (\\u0000)",
              arg.span,
            ),
          )
        }
        Ok(path)
      }
      _ =>
        Err(
          SqlError::new(
            InvalidIr,
            "`\{name}` expects a static string literal path",
            arg.span,
          ),
        )
    }
  }
  let (
    path,
    binary_as_string,
    file_row_number,
    hive_partitioning,
    union_by_name,
    has_explicit_opts,
  ) : (String, Bool, Bool, Bool?, Bool, Bool) = if name == "std.read_parquet" {
    match args {
      [path_arg] => {
        let p = match validate_path(path_arg) {
          Ok(v) => v
          Err(e) => return Err(e)
        }
        (p, false, false, None, false, false)
      }
      [path_arg, b_arg, f_arg, h_arg, u_arg] => {
        let p = match validate_path(path_arg) {
          Ok(v) => v
          Err(e) => return Err(e)
        }
        let b = match b_arg.kind {
          Literal(Bool(v)) => v
          _ =>
            return Err(
              SqlError::new(
                InvalidIr,
                "`std.read_parquet` `binary_as_string` must be a boolean literal",
                b_arg.span,
              ),
            )
        }
        let f = match f_arg.kind {
          Literal(Bool(v)) => v
          _ =>
            return Err(
              SqlError::new(
                InvalidIr,
                "`std.read_parquet` `file_row_number` must be a boolean literal",
                f_arg.span,
              ),
            )
        }
        let h : Bool? = match h_arg.kind {
          Literal(Bool(v)) => Some(v)
          Literal(Null) => None
          _ =>
            return Err(
              SqlError::new(
                InvalidIr,
                "`std.read_parquet` `hive_partitioning` must be a boolean or null literal",
                h_arg.span,
              ),
            )
        }
        let u = match u_arg.kind {
          Literal(Bool(v)) => v
          _ =>
            return Err(
              SqlError::new(
                InvalidIr,
                "`std.read_parquet` `union_by_name` must be a boolean literal",
                u_arg.span,
              ),
            )
        }
        let explicit = b || f || h is Some(_) || u
        (p, b, f, h, u, explicit)
      }
      [path_arg, b_arg, f_arg, h_arg, u_arg, exp_arg] => {
        let p = match validate_path(path_arg) {
          Ok(v) => v
          Err(e) => return Err(e)
        }
        let b = match b_arg.kind {
          Literal(Bool(v)) => v
          _ =>
            return Err(
              SqlError::new(
                InvalidIr,
                "`std.read_parquet` `binary_as_string` must be a boolean literal",
                b_arg.span,
              ),
            )
        }
        let f = match f_arg.kind {
          Literal(Bool(v)) => v
          _ =>
            return Err(
              SqlError::new(
                InvalidIr,
                "`std.read_parquet` `file_row_number` must be a boolean literal",
                f_arg.span,
              ),
            )
        }
        let h : Bool? = match h_arg.kind {
          Literal(Bool(v)) => Some(v)
          Literal(Null) => None
          _ =>
            return Err(
              SqlError::new(
                InvalidIr,
                "`std.read_parquet` `hive_partitioning` must be a boolean or null literal",
                h_arg.span,
              ),
            )
        }
        let u = match u_arg.kind {
          Literal(Bool(v)) => v
          _ =>
            return Err(
              SqlError::new(
                InvalidIr,
                "`std.read_parquet` `union_by_name` must be a boolean literal",
                u_arg.span,
              ),
            )
        }
        let explicit = match exp_arg.kind {
          Literal(Bool(v)) => v
          _ =>
            return Err(
              SqlError::new(
                InvalidIr,
                "`std.read_parquet` options flag must be a boolean literal",
                exp_arg.span,
              ),
            )
        }
        let has_non_default = b || f || h is Some(_) || u
        if !explicit && has_non_default {
          return Err(
            SqlError::new(
              InvalidIr,
              "`std.read_parquet` options flag is false while non-default parquet options are set",
              exp_arg.span,
            ),
          )
        }
        (p, b, f, h, u, explicit)
      }
      _ =>
        return Err(
          SqlError::new(
            InvalidIr,
            "`std.read_parquet` expects 1, 5, or 6 structured arguments, got \{args.length()}",
            span,
          ),
        )
    }
  } else {
    match args {
      [path_arg] => {
        let p = match validate_path(path_arg) {
          Ok(v) => v
          Err(e) => return Err(e)
        }
        (p, false, false, None, false, false)
      }
      _ =>
        return Err(
          SqlError::new(
            InvalidIr,
            "`\{name}` expects 1 structured path argument, got \{args.length()}",
            span,
          ),
        )
    }
  }
  let (q_path, _) = match quote_string_literal(path, self.dialect, span) {
    Ok(pair) => pair
    Err(e) => return Err(e)
  }
  let table_expr_sql : String = match (name, self.dialect) {
    ("std.read_csv", Duckdb) => "read_csv_auto(" + q_path + ")"
    ("std.read_json", Duckdb) => "read_json_auto(" + q_path + ")"
    ("std.read_parquet", Duckdb) => {
      let b_str = if binary_as_string { "true" } else { "false" }
      let f_str = if file_row_number { "true" } else { "false" }
      let h_str = match hive_partitioning {
        Some(true) => "true"
        Some(false) => "false"
        None => "NULL"
      }
      let u_str = if union_by_name { "true" } else { "false" }
      "read_parquet(" +
      q_path +
      ", binary_as_string = " +
      b_str +
      ", file_row_number = " +
      f_str +
      ", hive_partitioning = " +
      h_str +
      ", union_by_name = " +
      u_str +
      ")"
    }
    ("std.read_csv", Clickhouse) => "file(" + q_path + ", 'CSV')"
    ("std.read_parquet", Clickhouse) =>
      if has_explicit_opts {
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "`std.read_parquet` DuckDB-specific named options are not supported in `sql.clickhouse`",
            span,
            hint="omit DuckDB parquet options or target `sql.duckdb`",
          ),
        )
      } else {
        "file(" + q_path + ", 'Parquet')"
      }
    ("std.read_json", Clickhouse) => "file(" + q_path + ", 'JSONEachRow')"
    ("std.read_csv", Glaredb) => "csv_scan(" + q_path + ")"
    ("std.read_parquet", Glaredb) =>
      if has_explicit_opts {
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "`std.read_parquet` DuckDB-specific named options are not supported in `sql.glaredb`",
            span,
            hint="omit DuckDB parquet options or target `sql.duckdb`",
          ),
        )
      } else {
        "parquet_scan(" + q_path + ")"
      }
    ("std.read_csv", Generic) => "read_csv(" + q_path + ")"
    ("std.read_parquet", Generic) =>
      if has_explicit_opts {
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "`std.read_parquet` named options are only supported in `sql.duckdb`",
            span,
            hint="omit parquet options or target `sql.duckdb`",
          ),
        )
      } else {
        "read_parquet(" + q_path + ")"
      }
    ("std.read_json", Generic) => "read_json(" + q_path + ")"
    _ =>
      return Err(
        SqlError::new(
          UnsupportedFeature,
          "`\{name}` is not supported in `\{self.dialect.as_str()}` (target engine has no built-in file table function)",
          span,
          hint="use `sql.duckdb`, `sql.clickhouse`, `sql.glaredb`, or `sql.generic`",
        ),
      )
  }
  let full_sql = "SELECT * FROM " + table_expr_sql
  match self.budget.charge_bytes(utf8_byte_len(full_sql), span) {
    Ok(_) => Ok(RawSql(full_sql))
    Err(e) => Err(e)
  }
}

///|
/// Render a `RelationKind::SString` into `SqlBody::RawSql`.
fn Planner::build_sstring_body(
  self : Planner,
  parts : Array[@rq.InterpolatePart],
  span : @syntax.Span,
) -> Result[SqlBody, SqlError] {
  match parts {
    [
      Expr(
        {
          kind: BuiltinCall(
            "std.read_csv"
            | "std.read_parquet"
            | "std.read_json" as rf_name,
            rf_args,
          ),
          span: rf_span,
        },
        None,
      ),
    ] => return self.build_read_file_body(rf_name, rf_args, rf_span)
    _ => ()
  }
  let empty_ctx : ExprRenderCtx = {
    query: self.query,
    dialect: self.dialect,
    policy: self.policy,
    bindings: Map([]),
    qualify_source_cols: false,
    allow_aggregates: false,
    allow_windows: false,
    order_by_aliases: None,
    order_by_has_wildcard: false,
    expanding_cids: [],
    known_float_cids: self.known_float_cids,
    sstring_source_cids: self.sstring_source_cids,
    non_numeric_cids: self.non_numeric_cids,
    case_depth: 0,
    context: Scalar,
    validate_only: false,
    budget: self.budget,
  }
  let rendered = match render_sstring_parts(parts, span, empty_ctx) {
    Ok(s) => s
    Err(e) => return Err(e)
  }
  let trimmed = trim_ascii_ws(rendered)
  if trimmed.is_empty() {
    return Err(SqlError::new(InvalidIr, "empty s-string relation", span))
  }
  Ok(RawSql(trimmed))
}

///|
/// Validate pipeline structure and reject unsupported transforms/features upfront
/// so nothing is ever silently dropped.
fn Planner::validate_pipeline(
  self : Planner,
  transforms : Array[@rq.Transform],
  span : @syntax.Span,
) -> Result[Unit, SqlError] {
  if transforms.length() < 2 {
    return Err(
      SqlError::new(
        InvalidIr,
        "pipeline must begin with `From` and end with `Select`",
        span,
      ),
    )
  }
  match transforms[0] {
    From(_) => ()
    _ =>
      return Err(
        SqlError::new(
          InvalidIr,
          "pipeline must begin with `Transform::From`",
          span,
        ),
      )
  }
  match transforms[transforms.length() - 1] {
    Select(cids) =>
      if cids.is_empty() {
        return Err(
          SqlError::new(InvalidIr, "final `Select` cannot be empty", span),
        )
      }
    _ =>
      return Err(
        SqlError::new(
          InvalidIr,
          "pipeline must end with `Transform::Select`",
          span,
        ),
      )
  }
  for i in 1..<transforms.length() {
    match transforms[i] {
      From(_) =>
        return Err(
          SqlError::new(
            InvalidIr,
            "unexpected `From` transform after index 0 in pipeline",
            span,
          ),
        )
      Compute(comp) => {
        if comp.is_aggregation && comp.window is Some(_) {
          return Err(
            SqlError::new(
              InvalidIr,
              "compute cid \{comp.id} cannot be both an aggregation and a window computation",
              comp.span,
            ),
          )
        }
        match comp.window {
          Some(win) => {
            for pcid in win.partition {
              match self.require_column_meta(pcid, comp.span) {
                Ok(_) => ()
                Err(e) => return Err(e)
              }
            }
            for cs in win.sort {
              match self.require_column_meta(cs.column, comp.span) {
                Ok(_) => ()
                Err(e) => return Err(e)
              }
            }
          }
          None => ()
        }
      }
      Aggregate(part_cids, agg_cids) => {
        if part_cids.is_empty() && agg_cids.is_empty() {
          return Err(
            SqlError::new(
              InvalidIr,
              "`Aggregate` transform cannot have both empty partition and empty aggregate columns",
              span,
            ),
          )
        }
        for cid in part_cids {
          match self.require_column_meta(cid, span) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
        }
        for cid in agg_cids {
          match self.require_column_meta(cid, span) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
        }
      }
      Join(_, right_tref, _, jspan) =>
        match self.require_table_decl(right_tref.source, jspan) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
      SetOp(_, bottom_tref, mapping, sspan) => {
        match self.require_table_decl(bottom_tref.source, sspan) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
        if mapping.is_empty() {
          return Err(
            SqlError::new(
              InvalidIr,
              "`SetOp` transform cannot have an empty column mapping",
              sspan,
            ),
          )
        }
        for triple in mapping {
          let (out_cid, l_cid, r_cid) = triple
          match self.validate_setop_origin_acyclic(out_cid, sspan) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
          match self.validate_setop_origin_acyclic(l_cid, sspan) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
          match self.validate_setop_origin_acyclic(r_cid, sspan) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
        }
      }
      Take(take) => {
        for pcid in take.partition {
          match self.require_column_meta(pcid, span) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
        }
        for cs in take.sort {
          match self.require_column_meta(cs.column, span) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
        }
      }
      Select(cids) => {
        if cids.is_empty() {
          return Err(
            SqlError::new(InvalidIr, "`Select` transform cannot be empty", span),
          )
        }
        for cid in cids {
          match self.require_column_meta(cid, span) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
        }
      }
      Filter(_) => ()
      Sort(sorts) =>
        for cs in sorts {
          match self.require_column_meta(cs.column, span) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
        }
    }
  }
  Ok(())
}

///|
/// Check whether a pipeline `[From(tref), Select(final_cids)]` on a `Literal` table is an
/// exact identity projection (same columns in exact order with no renaming/subsetting).
fn Planner::is_identity_literal_pipeline(
  self : Planner,
  col_names : Array[String],
  tref : @rq.TableRef,
  transforms : Array[@rq.Transform],
) -> Bool {
  if transforms.length() != 2 {
    return false
  }
  match transforms[1] {
    Select(final_cids) => {
      if final_cids.length() != col_names.length() ||
        tref.columns.length() < col_names.length() {
        return false
      }
      for i in 0..<col_names.length() {
        let (_, expected_cid) = tref.columns[i]
        if final_cids[i] != expected_cid {
          return false
        }
        match self.query.column_meta(final_cids[i]) {
          Some(meta) =>
            match meta.name {
              Some(n) if n == col_names[i] => ()
              _ => return false
            }
          None => return false
        }
      }
      true
    }
    _ => false
  }
}

///|
/// Check whether a pipeline `[From(tref), Select([wc_cid])]` on an `SString` relation is a
/// pure pass-through with no subsequent transforms.
fn is_passthrough_sstring_pipeline(
  tref : @rq.TableRef,
  transforms : Array[@rq.Transform],
) -> Bool {
  if transforms.length() != 2 {
    return false
  }
  match transforms[1] {
    Select([cid]) => {
      for pair in tref.columns {
        match pair {
          (Wildcard, wc_cid) if wc_cid == cid => return true
          _ => ()
        }
      }
      false
    }
    _ => false
  }
}
