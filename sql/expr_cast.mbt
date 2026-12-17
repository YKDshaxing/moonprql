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
  let visited : Map[Int32, Bool] = Map([])
  for v in visiting {
    visited.set(v, true)
  }
  expr_is_statically_decimal_memo(expr, bindings, visited)
}

///|
fn expr_is_statically_decimal_memo(
  expr : @rq.Expr,
  bindings : Map[Int32, ColBinding],
  visited : Map[Int32, Bool],
) -> Bool {
  match expr.kind {
    Cast(_, ty) => is_decimal_cast_type(ty)
    Unary(Neg | Pos, inner) =>
      expr_is_statically_decimal_memo(inner, bindings, visited)
    ColumnRef(cid) =>
      if visited.contains(cid) {
        false
      } else {
        match bindings.get(cid) {
          Some(Inline(inner)) => {
            visited.set(cid, true)
            expr_is_statically_decimal_memo(inner, bindings, visited)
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
  let visited : Map[Int32, Bool] = Map([])
  for v in visiting {
    visited.set(v, true)
  }
  expr_is_statically_float_memo(expr, bindings, known_float_cids, visited)
}

///|
fn expr_is_statically_float_memo(
  expr : @rq.Expr,
  bindings : Map[Int32, ColBinding],
  known_float_cids : Map[Int32, Bool],
  visited : Map[Int32, Bool],
) -> Bool {
  match expr.kind {
    Literal(Float(_)) => true
    Unary(Neg | Pos, inner) =>
      expr_is_statically_float_memo(inner, bindings, known_float_cids, visited)
    Binary(DivFloat | Pow, _, _) => true
    Binary(Add | Sub | Mul | Mod | Coalesce, l, r) =>
      expr_is_statically_float_memo(l, bindings, known_float_cids, visited) ||
      expr_is_statically_float_memo(r, bindings, known_float_cids, visited)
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
            if expr_is_statically_float_memo(
                a, bindings, known_float_cids, visited,
              ) {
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
          expr_is_statically_float_memo(
            args[0],
            bindings,
            known_float_cids,
            visited,
          )
        "std.lag" | "std.lead" =>
          args.length() == 2 &&
          expr_is_statically_float_memo(
            args[1],
            bindings,
            known_float_cids,
            visited,
          )
        _ => false
      }
    Case(branches, otherwise) => {
      for br in branches {
        let (_, v) = br
        if expr_is_statically_float_memo(v, bindings, known_float_cids, visited) {
          return true
        }
      }
      match otherwise {
        Some(o) =>
          expr_is_statically_float_memo(o, bindings, known_float_cids, visited)
        None => false
      }
    }
    ColumnRef(cid) =>
      if known_float_cids.contains(cid) {
        true
      } else if visited.contains(cid) {
        false
      } else {
        match bindings.get(cid) {
          Some(Inline(inner)) => {
            visited.set(cid, true)
            expr_is_statically_float_memo(
              inner, bindings, known_float_cids, visited,
            )
          }
          Some(InlineWindow(comp)) => {
            visited.set(cid, true)
            expr_is_statically_float_memo(
              comp.expr,
              bindings,
              known_float_cids,
              visited,
            )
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
  let mut fm_active = false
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
      // Oracle `FM` is a stateful toggle: track `fm_active` so `%B`/`%A` enable
      // fill mode (suppressing trailing blank padding) and subsequent zero-padded
      // tokens toggle it back off instead of flipping it on/off every time.
      let ora_spec : (String, Bool)? = match spec {
        'Y' => Some(("YYYY", false))
        'y' => Some(("YY", false))
        'm' => Some(("MM", false))
        'd' => Some(("DD", false))
        'H' => Some(("HH24", false))
        'I' => Some(("HH12", false))
        'M' => Some(("MI", false))
        'S' => Some(("SS", false))
        'p' => Some(("AM", false))
        'b' => Some(("Mon", false))
        'B' => Some(("Month", true))
        'a' => Some(("Dy", false))
        'A' => Some(("Day", true))
        'j' => Some(("DDD", false))
        'F' => Some(("YYYY-MM-DD", false))
        'T' => Some(("HH24:MI:SS", false))
        'R' => Some(("HH24:MI", false))
        'V' => Some(("IW", false))
        'G' => Some(("IYYY", false))
        _ => None
      }
      match ora_spec {
        Some((tok, wants_fm)) => {
          match flush_lit() {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
          if wants_fm != fm_active {
            out.write_string("FM")
            fm_active = wants_fm
            prev_tok = ""
          }
          let ambiguous_merge = (prev_tok == "YY" && tok.has_prefix("Y")) ||
            (
              (prev_tok == "DD" || prev_tok == "YYYY-MM-DD") &&
              tok.has_prefix("D")
            ) ||
            (
              (prev_tok == "SS" || prev_tok == "HH24:MI:SS") &&
              tok.has_prefix("S")
            )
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
      // Oracle Datetime Format Models allow only `- / , . ; :` and space unquoted.
      let is_oracle_unquoted_punct = ch == '-' ||
        ch == '/' ||
        ch == ',' ||
        ch == '.' ||
        ch == ';' ||
        ch == ':' ||
        ch == ' '
      if !is_oracle_unquoted_punct {
        lit_needs_quote = true
      }
      lit_buf.push(ch)
      i += 1
    }
  }
  match flush_lit() {
    Ok(_) => {
      let result = out.to_string()
      // Oracle `ORA-01801` rejects overlong datetime format models (official docs warn of a
      // 22-unit model bound while real Oracle 19c/21c still accepts ISO-8601
      // `YYYY-MM-DD"T"HH24:MI:SS` at 23 bytes). Reject excessively long models conservatively
      // rather than splitting into multiple `TO_CHAR` calls that would re-evaluate the operand.
      if utf8_byte_len(result) > 64 {
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "translated `date.to_text` format model exceeds `sql.oracle` `TO_CHAR` length safety limit (64 bytes)",
            span,
            hint="shorten the format model or split static text with string concatenation outside `date.to_text`",
          ),
        )
      }
      Ok(result)
    }
    Err(e) => Err(e)
  }
}
