///|
/// Parse an unsigned 64-bit integer literal supporting `_` separators and `0x`/`0b`/`0o` prefixes.
/// Delegates to `@rq.parse_uint64_literal` so SQL and RQ share one exact parser.
fn parse_uint64_literal(raw : String) -> Int64? {
  @rq.parse_uint64_literal(raw)
}

///|
/// Evaluate an RQ expression as a static signed 64-bit integer (`_`, `0x`/`0b`/`0o`, unary `+`/`-`).
/// Delegates to `@rq.eval_const_int64` so SQL and RQ share one exact evaluator.
fn eval_const_int64(expr : @rq.Expr) -> Int64? {
  @rq.eval_const_int64(expr)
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
