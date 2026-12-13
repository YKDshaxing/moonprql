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
/// Expression rendering environment for a single SQL `SELECT` stage.
priv struct ExprRenderCtx {
  query : @rq.Query
  dialect : Dialect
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
  /// When `true`, perform full semantic/scope/arity/frame/dialect/node-budget validation
  /// without allocating discarded SQL strings or charging output bytes against `max_output_bytes`.
  validate_only : Bool
  budget : RenderBudget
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
/// accounting for built-in expansions that evaluate an argument multiple times (e.g. Generic
/// `std.text.starts_with` and Generic/SQLite dynamic `std.text.ends_with`).
fn count_expr_cid_refs_weighted(
  expr : @rq.Expr,
  dialect : Dialect,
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
    Unary(_, inner) | Cast(inner, _) =>
      count_expr_cid_refs_weighted(inner, dialect, weight, counts)
    Binary(_, lhs, rhs) => {
      count_expr_cid_refs_weighted(lhs, dialect, weight, counts)
      count_expr_cid_refs_weighted(rhs, dialect, weight, counts)
    }
    BuiltinCall(name, args) =>
      match (name, dialect, args) {
        ("std.text.starts_with", Generic | Mysql, [prefix, col]) => {
          // Generic emits `SUBSTRING(col, 1, LENGTH(prefix)) = prefix`;
          // MySQL emits `LEFT(col, CHAR_LENGTH(prefix)) = prefix` (`prefix` x2, `col` x1).
          count_expr_cid_refs_weighted(
            prefix,
            dialect,
            sat_mul_pos(weight, 2),
            counts,
          )
          count_expr_cid_refs_weighted(col, dialect, weight, counts)
        }
        (
          "std.text.starts_with",
          Sqlite
          | Postgres
          | Duckdb
          | Clickhouse
          | Bigquery,
          [prefix, col],
        ) => {
          // Single evaluation of both arguments (`INSTR`, `STARTS_WITH`, `startsWith`).
          count_expr_cid_refs_weighted(prefix, dialect, weight, counts)
          count_expr_cid_refs_weighted(col, dialect, weight, counts)
        }
        ("std.text.ends_with", Generic, [suffix, col]) => {
          // Generic emits `LENGTH(col) >= LENGTH(suf) AND SUBSTRING(col, LENGTH(col) - LENGTH(suf) + 1, LENGTH(suf)) = suf` (`suf` x4, `col` x3).
          count_expr_cid_refs_weighted(
            suffix,
            dialect,
            sat_mul_pos(weight, 4),
            counts,
          )
          count_expr_cid_refs_weighted(
            col,
            dialect,
            sat_mul_pos(weight, 3),
            counts,
          )
        }
        ("std.text.ends_with", Postgres | Mysql, [suffix, col]) => {
          // PostgreSQL emits `RIGHT(col, LENGTH(suffix)) = suffix`;
          // MySQL emits `RIGHT(col, CHAR_LENGTH(suffix)) = suffix` (`suffix` x2, `col` x1).
          count_expr_cid_refs_weighted(
            suffix,
            dialect,
            sat_mul_pos(weight, 2),
            counts,
          )
          count_expr_cid_refs_weighted(col, dialect, weight, counts)
        }
        ("std.text.ends_with", Duckdb | Clickhouse | Bigquery, [suffix, col]) => {
          // Single evaluation of both arguments (`ENDS_WITH`, `endsWith`).
          count_expr_cid_refs_weighted(suffix, dialect, weight, counts)
          count_expr_cid_refs_weighted(col, dialect, weight, counts)
        }
        ("std.text.ends_with", Sqlite, [suffix, col]) =>
          match suffix.kind {
            Literal(String(_)) | Literal(RawString(_)) =>
              // Literal shortcut evaluates `col` once (`INSTR(col, '') = 1` or `SUBSTR(CAST(pad || col AS BLOB), -k) = ...`).
              count_expr_cid_refs_weighted(col, dialect, weight, counts)
            _ => {
              // Dynamic SQLite `ends_with` expands `col` x3 and `suffix` x3.
              count_expr_cid_refs_weighted(
                suffix,
                dialect,
                sat_mul_pos(weight, 3),
                counts,
              )
              count_expr_cid_refs_weighted(
                col,
                dialect,
                sat_mul_pos(weight, 3),
                counts,
              )
            }
          }
        _ =>
          for a in args {
            count_expr_cid_refs_weighted(a, dialect, weight, counts)
          }
      }
    Case(branches, otherwise) => {
      for br in branches {
        let (cond, val) = br
        count_expr_cid_refs_weighted(cond, dialect, weight, counts)
        count_expr_cid_refs_weighted(val, dialect, weight, counts)
      }
      match otherwise {
        Some(o) => count_expr_cid_refs_weighted(o, dialect, weight, counts)
        None => ()
      }
    }
    SString(parts) | FString(parts) =>
      for p in parts {
        match p {
          Literal(_) => ()
          Expr(e, _) => count_expr_cid_refs_weighted(e, dialect, weight, counts)
        }
      }
    Array(items) =>
      for it in items {
        count_expr_cid_refs_weighted(it, dialect, weight, counts)
      }
    Range(start_opt, end_opt) => {
      match start_opt {
        Some(s) => count_expr_cid_refs_weighted(s, dialect, weight, counts)
        None => ()
      }
      match end_opt {
        Some(e) => count_expr_cid_refs_weighted(e, dialect, weight, counts)
        None => ()
      }
    }
  }
}

///|
/// Count weighted SQL-expansion `ColumnRef(cid)` occurrences in an `@rq.Expr`.
fn count_expr_cid_refs(
  expr : @rq.Expr,
  dialect : Dialect,
  counts : Map[Int32, Int32],
) -> Unit {
  count_expr_cid_refs_weighted(expr, dialect, 1, counts)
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
    Mysql | Clickhouse | Bigquery if is_float =>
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
    Postgres =>
      if sql_unit == "QUARTER" {
        if is_float {
          Err(
            SqlError::new(
              UnsupportedExpression,
              "fractional `quarter` interval literal `\{val}\{unit}` is not supported in `sql.postgres`",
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
                  "interval literal `\{val}\{unit}` overflows 64-bit integer when converted to months for `sql.postgres`",
                  span,
                ),
              )
          }
        }
      } else {
        Ok("INTERVAL '" + norm_val + " " + sql_unit + "'")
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
    Sqlite =>
      Err(
        SqlError::new(
          UnsupportedFeature,
          "interval literal `\{val}\{unit}` is not supported in `sql.sqlite`",
          span,
        ),
      )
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
              Ok(_) => Ok(atom_expr(p))
              Err(e) => Err(e)
            }
          }
        Err(e) => Err(e)
      }
    Unary(op, inner) => render_unary(op, inner, expr.span, ctx)
    Binary(op, lhs, rhs) => render_binary(op, lhs, rhs, expr.span, ctx)
    BuiltinCall(name, args) => render_builtin_call(name, args, expr.span, ctx)
    Cast(inner, ty) => {
      let sql_ty = match map_cast_type(ty, ctx.dialect, expr.span) {
        Ok(t) => t
        Err(e) => return Err(e)
      }
      let inner_r = match render_expr(inner, ctx) {
        Ok(r) => r
        Err(e) => return Err(e)
      }
      if ctx.validate_only {
        return Ok(atom_expr("0"))
      }
      let sql = "CAST(" + inner_r.sql + " AS " + sql_ty + ")"
      match ctx.budget.charge_bytes(10 + utf8_byte_len(sql_ty), expr.span) {
        Ok(_) => Ok(atom_expr(sql))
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
        Ok(_) => Ok(atom_expr(final_ref))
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
      let res = render_window_compute(comp, ctx)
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
fn render_literal(
  lit : @syntax.Literal,
  span : @syntax.Span,
  ctx : ExprRenderCtx,
) -> Result[RenderedExpr, SqlError] {
  if ctx.validate_only {
    match lit {
      Null | Bool(_) => return Ok(atom_expr("0"))
      Int(raw) =>
        return match normalize_int_literal(raw, span) {
          Ok(_) => Ok(atom_expr("0"))
          Err(e) => Err(e)
        }
      Float(raw) =>
        return match normalize_float_literal(raw, span) {
          Ok(_) => Ok(atom_expr("0"))
          Err(e) => Err(e)
        }
      String(s) | RawString(s) =>
        if ctx.dialect != Sqlite && contains_nul(s) {
          return Err(
            SqlError::new(
              UnsupportedExpression,
              "string literal containing NUL byte (\\u0000) is not supported in `\{ctx.dialect.as_str()}`",
              span,
              hint="use `sql.sqlite` or remove NUL bytes from string literals",
            ),
          )
        } else {
          return Ok(atom_expr("0"))
        }
      Date(s) =>
        if contains_nul(s) {
          return Err(
            SqlError::new(
              UnsupportedExpression,
              "date literal cannot contain NUL byte",
              span,
            ),
          )
        } else {
          return Ok(atom_expr("0"))
        }
      Time(s) =>
        if contains_nul(s) {
          return Err(
            SqlError::new(
              UnsupportedExpression,
              "time literal cannot contain NUL byte",
              span,
            ),
          )
        } else {
          return Ok(atom_expr("0"))
        }
      Timestamp(s) =>
        if contains_nul(s) {
          return Err(
            SqlError::new(
              UnsupportedExpression,
              "timestamp literal cannot contain NUL byte",
              span,
            ),
          )
        } else {
          return Ok(atom_expr("0"))
        }
      ValueAndUnit(val, unit) =>
        match ctx.dialect {
          Mysql =>
            return Err(
              SqlError::new(
                UnsupportedFeature,
                "standalone interval literal `\{val}\{unit}` is not supported in `sql.mysql` (MySQL `INTERVAL` is only valid in date `+`/`-` arithmetic)",
                span,
                hint="combine the interval with a date/timestamp expression using `+` or `-` (e.g. `dt + 3days`)",
              ),
            )
          _ =>
            return match render_interval_literal(val, unit, ctx.dialect, span) {
              Ok(_) => Ok(atom_expr("0"))
              Err(e) => Err(e)
            }
        }
    }
  }
  let rendered : RenderedExpr = match lit {
    Null => atom_expr("NULL")
    Bool(true) => atom_expr("TRUE")
    Bool(false) => atom_expr("FALSE")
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
      if contains_nul(s) {
        return Err(
          SqlError::new(
            UnsupportedExpression,
            "date literal cannot contain NUL byte",
            span,
          ),
        )
      }
      let q = quote_simple_sql_string_for_dialect(s, ctx.dialect)
      match ctx.dialect {
        Sqlite => atom_expr("DATE(" + q + ")")
        Clickhouse => atom_expr("toDate(" + q + ")")
        Mysql if has_backslash_or_ctrl(s) =>
          atom_expr("CAST(" + q + " AS DATE)")
        Generic | Postgres | Mysql | Duckdb | Bigquery => atom_expr("DATE " + q)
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
      let q = quote_simple_sql_string_for_dialect(s, ctx.dialect)
      match ctx.dialect {
        Sqlite => {
          let nq = quote_simple_sql_string_for_dialect(
            normalize_sqlite_temporal(s),
            ctx.dialect,
          )
          atom_expr("TIME(" + nq + ")")
        }
        Clickhouse => atom_expr(q)
        Mysql if has_backslash_or_ctrl(s) =>
          atom_expr("CAST(" + q + " AS TIME)")
        Generic | Postgres | Mysql | Duckdb | Bigquery => atom_expr("TIME " + q)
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
      let q = quote_simple_sql_string_for_dialect(s, ctx.dialect)
      match ctx.dialect {
        Sqlite => {
          let nq = quote_simple_sql_string_for_dialect(
            normalize_sqlite_temporal(s),
            ctx.dialect,
          )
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
        Postgres =>
          if timestamp_has_explicit_tz(s) {
            atom_expr("TIMESTAMP WITH TIME ZONE " + q)
          } else {
            atom_expr("TIMESTAMP " + q)
          }
        Mysql if has_backslash_or_ctrl(s) =>
          atom_expr("CAST(" + q + " AS DATETIME)")
        Generic | Mysql | Duckdb | Bigquery => atom_expr("TIMESTAMP " + q)
      }
    }
    ValueAndUnit(val, unit) =>
      match ctx.dialect {
        Mysql =>
          return Err(
            SqlError::new(
              UnsupportedFeature,
              "standalone interval literal `\{val}\{unit}` is not supported in `sql.mysql` (MySQL `INTERVAL` is only valid in date `+`/`-` arithmetic)",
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
    Ok(_) => Ok(rendered)
    Err(e) => Err(e)
  }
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
fn render_unary(
  op : @rq.UnaryOp,
  inner : @rq.Expr,
  span : @syntax.Span,
  ctx : ExprRenderCtx,
) -> Result[RenderedExpr, SqlError] {
  let r = match render_expr(inner, ctx) {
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
          Ok({
            sql: "-" + body,
            prec: PREC_UNARY,
            starts_with_minus: true,
            starts_with_plus: false,
          })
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
          Ok({
            sql: "+" + body,
            prec: PREC_UNARY,
            starts_with_minus: false,
            starts_with_plus: true,
          })
        Err(e) => Err(e)
      }
    }
    Not => {
      let body = if r.prec < PREC_ATOM { "(" + r.sql + ")" } else { r.sql }
      match ctx.budget.charge_bytes(6, span) {
        Ok(_) =>
          Ok({
            sql: "NOT " + body,
            prec: PREC_NOT,
            starts_with_minus: false,
            starts_with_plus: false,
          })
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
  match op {
    Eq =>
      if is_null_literal(rhs) {
        let l = match render_expr(lhs, ctx) {
          Ok(v) => v
          Err(e) => return Err(e)
        }
        if ctx.validate_only {
          return Ok(atom_expr("0"))
        }
        let l_sql = if l.prec <= PREC_CMP { "(" + l.sql + ")" } else { l.sql }
        match ctx.budget.charge_bytes(10, span) {
          Ok(_) =>
            Ok({
              sql: l_sql + " IS NULL",
              prec: PREC_CMP,
              starts_with_minus: l.prec > PREC_CMP && l.starts_with_minus,
              starts_with_plus: l.prec > PREC_CMP && l.starts_with_plus,
            })
          Err(e) => Err(e)
        }
      } else if is_null_literal(lhs) {
        let r = match render_expr(rhs, ctx) {
          Ok(v) => v
          Err(e) => return Err(e)
        }
        if ctx.validate_only {
          return Ok(atom_expr("0"))
        }
        let r_sql = if r.prec <= PREC_CMP { "(" + r.sql + ")" } else { r.sql }
        match ctx.budget.charge_bytes(10, span) {
          Ok(_) =>
            Ok({
              sql: r_sql + " IS NULL",
              prec: PREC_CMP,
              starts_with_minus: r.prec > PREC_CMP && r.starts_with_minus,
              starts_with_plus: r.prec > PREC_CMP && r.starts_with_plus,
            })
          Err(e) => Err(e)
        }
      } else {
        render_infix(" = ", PREC_CMP, true, false, lhs, rhs, span, ctx)
      }
    Ne =>
      if is_null_literal(rhs) {
        let l = match render_expr(lhs, ctx) {
          Ok(v) => v
          Err(e) => return Err(e)
        }
        if ctx.validate_only {
          return Ok(atom_expr("0"))
        }
        let l_sql = if l.prec <= PREC_CMP { "(" + l.sql + ")" } else { l.sql }
        match ctx.budget.charge_bytes(14, span) {
          Ok(_) =>
            Ok({
              sql: l_sql + " IS NOT NULL",
              prec: PREC_CMP,
              starts_with_minus: l.prec > PREC_CMP && l.starts_with_minus,
              starts_with_plus: l.prec > PREC_CMP && l.starts_with_plus,
            })
          Err(e) => Err(e)
        }
      } else if is_null_literal(lhs) {
        let r = match render_expr(rhs, ctx) {
          Ok(v) => v
          Err(e) => return Err(e)
        }
        if ctx.validate_only {
          return Ok(atom_expr("0"))
        }
        let r_sql = if r.prec <= PREC_CMP { "(" + r.sql + ")" } else { r.sql }
        match ctx.budget.charge_bytes(14, span) {
          Ok(_) =>
            Ok({
              sql: r_sql + " IS NOT NULL",
              prec: PREC_CMP,
              starts_with_minus: r.prec > PREC_CMP && r.starts_with_minus,
              starts_with_plus: r.prec > PREC_CMP && r.starts_with_plus,
            })
          Err(e) => Err(e)
        }
      } else {
        render_infix(" <> ", PREC_CMP, true, false, lhs, rhs, span, ctx)
      }
    Coalesce => {
      let items : Array[@rq.Expr] = []
      collect_coalesce_args(lhs, items)
      collect_coalesce_args(rhs, items)
      render_sql_func("COALESCE", items, span, ctx)
    }
    Or => render_infix(" OR ", PREC_OR, false, false, lhs, rhs, span, ctx)
    And => render_infix(" AND ", PREC_AND, false, false, lhs, rhs, span, ctx)
    Lt => render_infix(" < ", PREC_CMP, true, false, lhs, rhs, span, ctx)
    Lte => render_infix(" <= ", PREC_CMP, true, false, lhs, rhs, span, ctx)
    Gt => render_infix(" > ", PREC_CMP, true, false, lhs, rhs, span, ctx)
    Gte => render_infix(" >= ", PREC_CMP, true, false, lhs, rhs, span, ctx)
    Add => {
      if ctx.dialect == Mysql {
        let l_iv = resolve_mysql_interval_literal(lhs, ctx.bindings, [])
        let r_iv = resolve_mysql_interval_literal(rhs, ctx.bindings, [])
        match (l_iv, r_iv) {
          (None, Some((val, unit, iv_span))) => {
            let l = match render_expr(lhs, ctx) {
              Ok(v) => v
              Err(e) => return Err(e)
            }
            let iv_sql = match
              render_interval_literal(val, unit, Mysql, iv_span) {
              Ok(s) => s
              Err(e) => return Err(e)
            }
            if ctx.validate_only {
              return Ok(atom_expr("0"))
            }
            // Emit nested `DATE_ADD(dt, INTERVAL ...)` so expression-tree associativity
            // (e.g. `1month + (@2023-02-28 + 1day)` vs `(1month + @2023-02-28) + 1day`) is exact.
            let sql = "DATE_ADD(" + l.sql + ", " + iv_sql + ")"
            return match
              ctx.budget.charge_bytes(utf8_byte_len(iv_sql) + 14, span) {
              Ok(_) => Ok(atom_expr(sql))
              Err(e) => Err(e)
            }
          }
          (Some((val, unit, iv_span)), None) => {
            let iv_sql = match
              render_interval_literal(val, unit, Mysql, iv_span) {
              Ok(s) => s
              Err(e) => return Err(e)
            }
            let r = match render_expr(rhs, ctx) {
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
      render_infix(" + ", PREC_ADD, false, false, lhs, rhs, span, ctx)
    }
    Sub => {
      if ctx.dialect == Mysql {
        let l_iv = resolve_mysql_interval_literal(lhs, ctx.bindings, [])
        let r_iv = resolve_mysql_interval_literal(rhs, ctx.bindings, [])
        match (l_iv, r_iv) {
          (None, Some((val, unit, iv_span))) => {
            let l = match render_expr(lhs, ctx) {
              Ok(v) => v
              Err(e) => return Err(e)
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
      render_infix(" - ", PREC_ADD, false, true, lhs, rhs, span, ctx)
    }
    Mul => render_infix(" * ", PREC_MUL, false, true, lhs, rhs, span, ctx)
    Mod =>
      match ctx.dialect {
        Bigquery => render_sql_func("MOD", [lhs, rhs], span, ctx)
        _ => render_infix(" % ", PREC_MUL, false, true, lhs, rhs, span, ctx)
      }
    DivFloat =>
      match ctx.dialect {
        Sqlite | Postgres => {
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
          let r_sql = if r.prec <= PREC_MUL { "(" + r.sql + ")" } else { r.sql }
          let cast_ty = match ctx.dialect {
            Sqlite => "REAL"
            _ => "DOUBLE PRECISION"
          }
          let sql = "CAST(" + l.sql + " AS " + cast_ty + ") / " + r_sql
          match ctx.budget.charge_bytes(30, span) {
            Ok(_) =>
              Ok({
                sql,
                prec: PREC_MUL,
                starts_with_minus: false,
                starts_with_plus: false,
              })
            Err(e) => Err(e)
          }
        }
        Generic | Mysql | Duckdb | Clickhouse | Bigquery =>
          render_infix(" / ", PREC_MUL, false, true, lhs, rhs, span, ctx)
      }
    DivInt =>
      match ctx.dialect {
        Mysql =>
          render_infix(" DIV ", PREC_MUL, false, true, lhs, rhs, span, ctx)
        Duckdb =>
          if expr_is_statically_float(lhs, ctx.bindings, ctx.known_float_cids, []) ||
            expr_is_statically_float(rhs, ctx.bindings, ctx.known_float_cids, []) {
            // DuckDB `//` behaves like `/` (returning DOUBLE) on floating-point operands;
            // explicitly truncate toward zero to BIGINT while keeping exact 64-bit `//` for ints.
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
            render_infix(" // ", PREC_MUL, false, true, lhs, rhs, span, ctx)
          }
        Clickhouse => render_sql_func("intDiv", [lhs, rhs], span, ctx)
        Postgres => {
          // Exact arbitrary-precision integer quotient truncated toward zero via `DIV(NUMERIC, NUMERIC)`
          // (avoids IEEE-754 FLOAT8 53-bit precision loss on 64-bit integers like `2^53 + 1`).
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
            // Exact 64-bit integer/NUMERIC division truncated toward zero without FLOAT64 rounding.
            render_sql_func("DIV", [lhs, rhs], span, ctx)
          }
        Generic | Sqlite => {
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
        Sqlite =>
          Err(
            SqlError::new(
              UnsupportedFeature,
              "power operator `**` is not supported in `sql.sqlite` (default SQLite builds omit math extensions)",
              span,
              hint="use `sql.generic` or rewrite small integer powers via multiplication",
            ),
          )
        _ => render_sql_func("POWER", [lhs, rhs], span, ctx)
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
  if ctx.validate_only {
    for arg in args {
      match render_expr(arg, ctx) {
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
    let r = match render_expr(args[i], ctx) {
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
  match ctx.dialect {
    Sqlite =>
      Err(
        SqlError::new(
          UnsupportedFeature,
          "regex match (`~=` / `std.regex`) is not supported in `sql.sqlite` (default SQLite builds do not register `REGEXP`)",
          span,
          hint="use `sql.generic` or `std.text.contains` / `starts_with` / `ends_with`",
        ),
      )
    Generic | Postgres =>
      render_infix(" ~ ", PREC_CMP, true, false, text_expr, pat_expr, span, ctx)
    Mysql => render_sql_func("REGEXP_LIKE", [text_expr, pat_expr], span, ctx)
    Duckdb =>
      render_sql_func("REGEXP_MATCHES", [text_expr, pat_expr], span, ctx)
    Clickhouse => render_sql_func("match", [text_expr, pat_expr], span, ctx)
    Bigquery =>
      render_sql_func("REGEXP_CONTAINS", [text_expr, pat_expr], span, ctx)
  }
}

///|
fn render_in(
  val_expr : @rq.Expr,
  container_expr : @rq.Expr,
  span : @syntax.Span,
  ctx : ExprRenderCtx,
) -> Result[RenderedExpr, SqlError] {
  let val = match render_expr(val_expr, ctx) {
    Ok(v) => v
    Err(e) => return Err(e)
  }
  let val_sql = if val.prec <= PREC_CMP { "(" + val.sql + ")" } else { val.sql }
  let val_neg = val.prec > PREC_CMP && val.starts_with_minus
  let val_pos = val.prec > PREC_CMP && val.starts_with_plus
  match container_expr.kind {
    Range(Some(lo), Some(hi)) => {
      let lo_r = match render_expr(lo, ctx) {
        Ok(v) => v
        Err(e) => return Err(e)
      }
      let hi_r = match render_expr(hi, ctx) {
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
          Ok({
            sql,
            prec: PREC_CMP,
            starts_with_minus: val_neg,
            starts_with_plus: val_pos,
          })
        Err(e) => Err(e)
      }
    }
    Range(Some(lo), None) => {
      let lo_r = match render_expr(lo, ctx) {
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
          Ok({
            sql: val_sql + " >= " + lo_sql,
            prec: PREC_CMP,
            starts_with_minus: val_neg,
            starts_with_plus: val_pos,
          })
        Err(e) => Err(e)
      }
    }
    Range(None, Some(hi)) => {
      let hi_r = match render_expr(hi, ctx) {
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
          Ok({
            sql: val_sql + " <= " + hi_sql,
            prec: PREC_CMP,
            starts_with_minus: val_neg,
            starts_with_plus: val_pos,
          })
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
          match render_expr(item, ctx) {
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
        let item_r = match render_expr(items[i], ctx) {
          Ok(v) => v
          Err(e) => return Err(e)
        }
        sb.write_string(item_r.sql)
      }
      sb.write_char(')')
      match ctx.budget.charge_bytes(8 + items.length() * 2, span) {
        Ok(_) =>
          Ok({
            sql: sb.to_string(),
            prec: PREC_CMP,
            starts_with_minus: val_neg,
            starts_with_plus: val_pos,
          })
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
/// Matches `prqlc` 0.13.14: `sql.sqlite` uses ` || ` (parenthesizing any piece
/// whose precedence is `< PREC_ATOM` to avoid SQLite's high `||` binding power),
/// while every other dialect uses `CONCAT(...)`, so engines whose `CONCAT`
/// skips `NULL` (PostgreSQL, DuckDB) do not silently turn the whole string
/// into `NULL`.
fn join_concat_pieces(
  pieces : Array[RenderedExpr],
  span : @syntax.Span,
  ctx : ExprRenderCtx,
) -> Result[RenderedExpr, SqlError] {
  if ctx.validate_only {
    return Ok(atom_expr("0"))
  }
  if pieces.is_empty() {
    match ctx.budget.charge_bytes(2, span) {
      Ok(_) => return Ok(atom_expr("''"))
      Err(e) => return Err(e)
    }
  }
  if pieces.length() == 1 {
    return Ok(pieces[0])
  }
  if ctx.dialect != Sqlite {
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
      Ok(_) => Ok(atom_expr(sb.to_string()))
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
      Ok({
        sql: sb.to_string(),
        prec: PREC_CONCAT,
        starts_with_minus: false,
        starts_with_plus: false,
      })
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
        render_sql_func("COALESCE", args, span, ctx)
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
        let r = match render_expr(a, ctx) {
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
    "std.text.length" => {
      let fname = match ctx.dialect {
        Mysql | Clickhouse => "CHAR_LENGTH"
        _ => "LENGTH"
      }
      expect_1_func(fname, name, args, span, ctx)
    }
    "std.text.replace" =>
      // RQ order: [pattern, replacement, column] -> SQL: REPLACE(column, pattern, replacement)
      match args {
        [pat, rep, col] =>
          render_sql_func("REPLACE", [col, pat, rep], span, ctx)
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
            Sqlite | Bigquery => "SUBSTR"
            Clickhouse => "substringUTF8"
            Generic | Postgres | Mysql | Duckdb => "SUBSTRING"
          }
          render_sql_func(fname, [col, offset, length], span, ctx)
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
          let sub_r = match render_expr(sub, ctx) {
            Ok(v) => v
            Err(e) => return Err(e)
          }
          let col_r = match render_expr(col, ctx) {
            Ok(v) => v
            Err(e) => return Err(e)
          }
          if ctx.validate_only {
            return Ok(atom_expr("0"))
          }
          let sql = match ctx.dialect {
            Sqlite => "INSTR(" + col_r.sql + ", " + sub_r.sql + ") > 0"
            Clickhouse => "position(" + col_r.sql + ", " + sub_r.sql + ") > 0"
            Bigquery => "STRPOS(" + col_r.sql + ", " + sub_r.sql + ") > 0"
            Generic | Postgres | Mysql | Duckdb => {
              let sub_sql = if sub_r.prec <= PREC_CMP {
                "(" + sub_r.sql + ")"
              } else {
                sub_r.sql
              }
              "POSITION(" + sub_sql + " IN " + col_r.sql + ") > 0"
            }
          }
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
          let p_r = match render_expr(prefix, ctx) {
            Ok(v) => v
            Err(e) => return Err(e)
          }
          let c_r = match render_expr(col, ctx) {
            Ok(v) => v
            Err(e) => return Err(e)
          }
          if ctx.validate_only {
            return Ok(atom_expr("0"))
          }
          match ctx.dialect {
            Sqlite => {
              // SQLite `INSTR(col, prefix) = 1` evaluates both arguments once,
              // preserves NUL bytes, handles empty/NULL/Unicode, and avoids
              // TEXT vs INTEGER/REAL affinity mismatches.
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
            Postgres | Duckdb | Bigquery => {
              let sql = "STARTS_WITH(" + c_r.sql + ", " + p_r.sql + ")"
              match ctx.budget.charge_bytes(16, span) {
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
            Mysql => {
              let p_eq = if p_r.prec <= PREC_CMP {
                "(" + p_r.sql + ")"
              } else {
                p_r.sql
              }
              let sql = "LEFT(" +
                c_r.sql +
                ", CHAR_LENGTH(" +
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
            Generic => {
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
          let s_r = match render_expr(suffix, ctx) {
            Ok(v) => v
            Err(e) => return Err(e)
          }
          let c_r = match render_expr(col, ctx) {
            Ok(v) => v
            Err(e) => return Err(e)
          }
          if ctx.validate_only {
            return Ok(atom_expr("0"))
          }
          match ctx.dialect {
            Sqlite => {
              // SQLite BLOB byte-level comparison preserves NUL bytes and eliminates
              // TEXT vs INTEGER/REAL affinity mismatches; prepending a 1-byte ASCII pad
              // guarantees `col = ''` never becomes a 0-byte BLOB (`SUBSTR(X'', ...)` -> NULL).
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
            Clickhouse => {
              let sql = "endsWith(" + c_r.sql + ", " + s_r.sql + ")"
              match ctx.budget.charge_bytes(13, span) {
                Ok(_) => Ok(atom_expr(sql))
                Err(e) => Err(e)
              }
            }
            Postgres | Mysql => {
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
            Generic => {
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
      // 1-arg: [col] -> ROUND(col); 2-arg: [digits, col] -> ROUND(col, digits)
      // PostgreSQL requires `NUMERIC` as first argument for 2-arg `ROUND(val, digits)`.
      match args {
        [col] => render_sql_func("ROUND", [col], span, ctx)
        [digits, col] =>
          match ctx.dialect {
            Postgres => {
              let col_r = match render_expr(col, ctx) {
                Ok(v) => v
                Err(e) => return Err(e)
              }
              let digits_r = match render_expr(digits, ctx) {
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
            _ => render_sql_func("ROUND", [col, digits], span, ctx)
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
    "std.math.ceil" => generic_only_math_1("CEIL", name, args, span, ctx)
    "std.math.sqrt" => generic_only_math_1("SQRT", name, args, span, ctx)
    "std.math.ln" => generic_only_math_1("LN", name, args, span, ctx)
    "std.math.log10" => generic_only_math_1("LOG10", name, args, span, ctx)
    "std.math.exp" => generic_only_math_1("EXP", name, args, span, ctx)
    "std.math.pow" =>
      // RQ order: [exp, base] -> SQL: POWER(base, exp)
      match ctx.dialect {
        Sqlite =>
          Err(
            SqlError::new(
              UnsupportedFeature,
              "`std.math.pow` is not supported in `sql.sqlite` (default SQLite builds omit math extensions)",
              span,
              hint="use `sql.generic`",
            ),
          )
        _ =>
          match args {
            [exp, base] => render_sql_func("POWER", [base, exp], span, ctx)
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
            Sqlite => render_sql_func("STRFTIME", [fmt, col], span, ctx)
            Generic => render_sql_func("TO_CHAR", [col, fmt], span, ctx)
            Postgres => {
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
                      "`std.date.to_text` requires a static format string literal in `sql.postgres` to translate PRQL chrono directives to `TO_CHAR`",
                      fmt.span,
                      hint="pass a string literal such as `\"%Y-%m-%d\"`",
                    ),
                  )
              }
              let pg_pat = match
                translate_chrono_to_pg_to_char(raw_fmt, fmt.span) {
                Ok(p) => p
                Err(e) => return Err(e)
              }
              let col_r = match render_expr(col, ctx) {
                Ok(v) => v
                Err(e) => return Err(e)
              }
              let (q_pat, _) = match
                quote_string_literal(pg_pat, Postgres, fmt.span) {
                Ok(p) => p
                Err(e) => return Err(e)
              }
              if ctx.validate_only {
                return Ok(atom_expr("0"))
              }
              let sql = "TO_CHAR(" + col_r.sql + ", " + q_pat + ")"
              match ctx.budget.charge_bytes(12 + utf8_byte_len(q_pat), span) {
                Ok(_) => Ok(atom_expr(sql))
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
              let col_r = match render_expr(col, ctx) {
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
            Duckdb => render_sql_func("STRFTIME", [col, fmt], span, ctx)
            Clickhouse =>
              render_sql_func("formatDateTime", [col, fmt], span, ctx)
            Bigquery => {
              // BigQuery `FORMAT_TIMESTAMP` rejects `DATE` / `TIME` / `DATETIME` arguments
              // (no implicit cast from DATE/TIME to TIMESTAMP); dispatch to `FORMAT_DATE`,
              // `FORMAT_TIME`, or `FORMAT_DATETIME` when statically known.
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
              render_sql_func(bq_fn, [fmt, col], span, ctx)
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
              Ok(_) => Ok(atom_expr("COUNT(*)"))
              Err(e) => Err(e)
            }
          }
        [x] =>
          // PRQL 0.13.14 `std.count` counts rows (including NULLs), so 1-arg `count expr`
          // compiles to `COUNT(*)` under both `Generic` and `Sqlite`. Validate `x` in
          // `validate_only` mode so huge discarded literals never allocate temp SQL or
          // inflate `max_output_bytes`, while preserving fail-closed checks and `remaining_nodes`.
          match validate_discarded_expr(x, arg_ctx) {
            Ok(_) =>
              if ctx.validate_only {
                Ok(atom_expr("0"))
              } else {
                match ctx.budget.charge_bytes(8, span) {
                  Ok(_) => Ok(atom_expr("COUNT(*)"))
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
        Ok(_) => Ok(atom_expr("COALESCE(" + sum.sql + ", 0)"))
        Err(e) => Err(e)
      }
    }
    "std.average" => {
      let arg_ctx = match require_aggregate_ctx(name, span, ctx) {
        Ok(c) => c
        Err(e) => return Err(e)
      }
      expect_1_func("AVG", name, args, span, arg_ctx)
    }
    "std.min" => {
      let arg_ctx = match require_aggregate_ctx(name, span, ctx) {
        Ok(c) => c
        Err(e) => return Err(e)
      }
      expect_1_func("MIN", name, args, span, arg_ctx)
    }
    "std.max" => {
      let arg_ctx = match require_aggregate_ctx(name, span, ctx) {
        Ok(c) => c
        Err(e) => return Err(e)
      }
      expect_1_func("MAX", name, args, span, arg_ctx)
    }
    "std.any" => {
      let arg_ctx = match require_aggregate_ctx(name, span, ctx) {
        Ok(c) => c
        Err(e) => return Err(e)
      }
      match args {
        [x] =>
          match ctx.dialect {
            Generic | Postgres | Duckdb =>
              render_sql_func("BOOL_OR", [x], span, arg_ctx)
            Bigquery => render_sql_func("LOGICAL_OR", [x], span, arg_ctx)
            Sqlite | Mysql | Clickhouse => {
              // Boolean-OR aggregate for dialects without `BOOL_OR` / `LOGICAL_OR`:
              // non-zero => 1, zero => 0, NULL ignored, all-NULL/empty => NULL.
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
            Generic | Postgres | Duckdb =>
              render_sql_func("BOOL_AND", [x], span, arg_ctx)
            Bigquery => render_sql_func("LOGICAL_AND", [x], span, arg_ctx)
            Sqlite | Mysql | Clickhouse => {
              // Boolean-AND aggregate for dialects without `BOOL_AND` / `LOGICAL_AND`:
              // all non-zero => 1, any zero => 0, NULL ignored, all-NULL/empty => NULL.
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
      match ctx.dialect {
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
        Mysql => expect_1_func("STDDEV_SAMP", name, args, span, arg_ctx)
        Generic | Postgres | Duckdb | Bigquery =>
          expect_1_func("STDDEV", name, args, span, arg_ctx)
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
  Ok({ ..ctx, allow_aggregates: false, allow_windows: false, })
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
) -> Result[String, SqlError] {
  let keep_alias_guard = match ctx.dialect {
    Clickhouse | Duckdb | Bigquery => true
    _ => false
  }
  let over_ctx : ExprRenderCtx = {
    ..ctx,
    allow_aggregates: false,
    allow_windows: false,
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
    // BigQuery forbids BOTH constant/literal expressions AND `FLOAT64` expressions in window
    // `PARTITION BY`. Validate every key in BOTH `validate_only` and emission modes, omit pure
    // constants (semantically single partition), and explicitly reject statically-float keys.
    let eff_partition : Array[Int32] = []
    for pcid in partition {
      let pspan = match over_ctx.query.column_meta(pcid) {
        Some(m) => m.span
        None => span
      }
      if ctx.dialect == Bigquery {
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
        if expr_is_statically_float(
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
  if ctx.dialect == Bigquery && win.sort.is_empty() {
    match name {
      "std.rank"
      | "std.rank_dense"
      | "std.lag"
      | "std.lead"
      | "std.first"
      | "std.last" =>
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "window function `\{name}` requires an explicit `ORDER BY` (`window sort:...`) in `sql.bigquery`",
            comp.span,
            hint="specify ordering via `window sort:<col> (...)`",
          ),
        )
      _ => ()
    }
  }
  let arg_ctx : ExprRenderCtx = {
    ..ctx,
    allow_aggregates: false,
    allow_windows: false,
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
            Generic | Postgres | Duckdb =>
              match render_sql_func("BOOL_OR", [x], span, arg_ctx) {
                Ok(r) => r.sql
                Err(e) => return Err(e)
              }
            Bigquery =>
              match render_sql_func("LOGICAL_OR", [x], span, arg_ctx) {
                Ok(r) => r.sql
                Err(e) => return Err(e)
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
            Generic | Postgres | Duckdb =>
              match render_sql_func("BOOL_AND", [x], span, arg_ctx) {
                Ok(r) => r.sql
                Err(e) => return Err(e)
              }
            Bigquery =>
              match render_sql_func("LOGICAL_AND", [x], span, arg_ctx) {
                Ok(r) => r.sql
                Err(e) => return Err(e)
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
        Mysql =>
          match expect_1_func("STDDEV_SAMP", name, args, span, arg_ctx) {
            Ok(r) => r.sql
            Err(e) => return Err(e)
          }
        Generic | Postgres | Duckdb | Bigquery =>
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
    _ => win.frame
  }
  let over_sql = match
    render_over_clause(win.partition, win.sort, effective_frame, comp.span, ctx) {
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
    [a] => render_sql_func(sql_name, [a], span, ctx)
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
    Sqlite =>
      Err(
        SqlError::new(
          UnsupportedFeature,
          "`\{prql_name}` is not supported in `sql.sqlite` (default SQLite builds omit math extensions)",
          span,
          hint="use `sql.generic`",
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
  if ctx.validate_only {
    for br in branches {
      let (cond, val) = br
      match render_expr(cond, ctx) {
        Ok(_) => ()
        Err(e) => return Err(e)
      }
      match render_expr(val, ctx) {
        Ok(_) => ()
        Err(e) => return Err(e)
      }
    }
    match otherwise {
      Some(o) =>
        match render_expr(o, ctx) {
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
    let cond_r = match render_expr(cond, ctx) {
      Ok(v) => v
      Err(e) => return Err(e)
    }
    let val_r = match render_expr(val, ctx) {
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
      let o_r = match render_expr(o, ctx) {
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
    Ok(_) => Ok(atom_expr(sb.to_string()))
    Err(e) => Err(e)
  }
}

///|
fn render_sstring_parts(
  parts : Array[@rq.InterpolatePart],
  span : @syntax.Span,
  ctx : ExprRenderCtx,
) -> Result[String, SqlError] {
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
      Expr(e, Some(fmt)) =>
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "format specifier `:\{fmt}` in s-string interpolation is not supported",
            e.span,
          ),
        )
      Expr(e, None) => {
        let r = match render_expr(e, ctx) {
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
        Expr(e, Some(fmt)) =>
          return Err(
            SqlError::new(
              UnsupportedFeature,
              "format specifier `:\{fmt}` in s-string interpolation is not supported",
              e.span,
            ),
          )
        Expr(e, None) => {
          match render_expr(e, ctx) {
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
        Expr(e, Some(fmt)) =>
          return Err(
            SqlError::new(
              UnsupportedFeature,
              "format specifier `:\{fmt}` in f-string interpolation is not supported",
              e.span,
            ),
          )
        Expr(e, None) =>
          match render_expr(e, ctx) {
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
      Expr(e, Some(fmt)) =>
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "format specifier `:\{fmt}` in f-string interpolation is not supported",
            e.span,
          ),
        )
      Expr(e, None) => {
        let r = match render_expr(e, ctx) {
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
/// Format a `LimitClause` into dialect-specific SQL (`LIMIT -1 OFFSET N` on SQLite for open upper bounds).
fn render_limit_clause(clause : LimitClause, dialect : Dialect) -> String? {
  match clause {
    NoOp => None
    ParamLimit(p) => Some("LIMIT " + p)
    Static(Some(lim), None) => Some("LIMIT " + lim.to_string())
    Static(Some(lim), Some(off)) =>
      Some("LIMIT " + lim.to_string() + " OFFSET " + off.to_string())
    Static(None, Some(off)) =>
      match dialect {
        Sqlite => Some("LIMIT -1 OFFSET " + off.to_string())
        Mysql | Clickhouse =>
          Some("LIMIT 18446744073709551615 OFFSET " + off.to_string())
        Generic | Postgres | Duckdb | Bigquery =>
          Some("OFFSET " + off.to_string())
      }
    Static(None, None) => None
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
        Generic | Postgres | Mysql | Duckdb | Clickhouse | Bigquery =>
          { kind: Binary(Lte, rank_ref, { kind: Param(name), span, }), span, }
      }
    NoOp => { kind: Binary(Gte, rank_ref, int_lit(1L)), span, }
  }
}
