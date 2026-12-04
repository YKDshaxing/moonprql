///|
/// Target SQL dialect implemented by the Commit 3 SQL backend.
#derive(Eq, Debug)
pub(all) enum Dialect {
  Generic
  Sqlite
}

///|
/// Canonical PRQL target name for this SQL dialect (`"sql.generic"` or `"sql.sqlite"`).
pub fn Dialect::as_str(self : Dialect) -> String {
  match self {
    Generic => "sql.generic"
    Sqlite => "sql.sqlite"
  }
}

///|
/// Return the list of SQL dialect targets implemented by the SQL backend.
pub fn implemented_dialects() -> Array[String] {
  ["sql.generic", "sql.sqlite"]
}

///|
/// Parse a PRQL target string into an implemented `Dialect`.
/// Accepts `"sql.generic"` / `"generic"` and `"sql.sqlite"` / `"sqlite"`.
/// Explicitly rejects known unimplemented targets and unknown targets with `UnsupportedDialect`.
pub fn Dialect::from_target(target : String) -> Result[Dialect, SqlError] {
  match target {
    "sql.generic" | "generic" => Ok(Generic)
    "sql.sqlite" | "sqlite" => Ok(Sqlite)
    "sql.postgres"
    | "postgres"
    | "sql.mysql"
    | "mysql"
    | "sql.duckdb"
    | "duckdb"
    | "sql.clickhouse"
    | "clickhouse"
    | "sql.bigquery"
    | "bigquery" =>
      Err(
        SqlError::new(
          UnsupportedDialect,
          "target dialect `\{target}` is not implemented yet; the SQL backend currently implements `sql.generic` and `sql.sqlite`",
          @syntax.Span::empty(0),
          hint="use `sql.generic` or `sql.sqlite`",
        ),
      )
    _ =>
      Err(
        SqlError::new(
          UnsupportedDialect,
          "unknown or unsupported SQL target dialect `\{target}`; the SQL backend currently implements `sql.generic` and `sql.sqlite`",
          @syntax.Span::empty(0),
          hint="use `sql.generic` or `sql.sqlite`",
        ),
      )
  }
}

///|
/// Code-generation and safety configuration for compiling RQ IR to SQL.
#derive(Eq, Debug)
pub(all) struct CompileOptions {
  target : Dialect?
  format : Bool
  signature_comment : Bool
  limits : @rq.CompileLimits
}

///|
/// Default SQL compilation options: inherit target from `QueryDef` (falling back
/// to `Dialect::Generic`), pretty-formatted output, no signature comment, and default limits.
pub fn CompileOptions::default() -> CompileOptions {
  {
    target: None,
    format: true,
    signature_comment: false,
    limits: @rq.CompileLimits::default(),
  }
}

///|
/// Convenience constructor for `CompileOptions` pinning an explicit target dialect.
pub fn CompileOptions::for_dialect(dialect : Dialect) -> CompileOptions {
  {
    target: Some(dialect),
    format: true,
    signature_comment: false,
    limits: @rq.CompileLimits::default(),
  }
}

///|
/// Compute the UTF-8 byte length of a string (not UTF-16 code units).
fn utf8_byte_len(s : String) -> Int32 {
  let mut total : Int32 = 0
  for ch in s {
    let code = ch.to_int()
    if code <= 0x7F {
      total += 1
    } else if code <= 0x7FF {
      total += 2
    } else if code <= 0xFFFF {
      total += 3
    } else {
      total += 4
    }
  }
  total
}

///|
/// Convert ASCII uppercase characters to lowercase without altering non-ASCII code points.
fn ascii_to_lower(s : String) -> String {
  let sb = StringBuilder()
  for ch in s {
    if ch >= 'A' && ch <= 'Z' {
      sb.write_char((ch.to_int() + 32).unsafe_to_char())
    } else {
      sb.write_char(ch)
    }
  }
  sb.to_string()
}

///|
/// Convert ASCII lowercase characters to uppercase without altering non-ASCII code points.
fn ascii_to_upper(s : String) -> String {
  let sb = StringBuilder()
  for ch in s {
    if ch >= 'a' && ch <= 'z' {
      sb.write_char((ch.to_int() - 32).unsafe_to_char())
    } else {
      sb.write_char(ch)
    }
  }
  sb.to_string()
}

///|
/// Trim leading and trailing ASCII whitespace (`' '`, `'\t'`, `'\n'`, `'\r'`).
fn trim_ascii_ws(s : String) -> String {
  let chars : Array[Char] = []
  for ch in s {
    chars.push(ch)
  }
  let mut lo : Int32 = 0
  let mut hi : Int32 = chars.length()
  while lo < hi && is_ascii_ws(chars[lo]) {
    lo += 1
  }
  while hi > lo && is_ascii_ws(chars[hi - 1]) {
    hi -= 1
  }
  let sb = StringBuilder()
  for i in lo..<hi {
    sb.write_char(chars[i])
  }
  sb.to_string()
}

///|
fn is_ascii_ws(ch : Char) -> Bool {
  ch == ' ' || ch == '\t' || ch == '\n' || ch == '\r'
}

///|
fn is_ascii_lower(ch : Char) -> Bool {
  ch >= 'a' && ch <= 'z'
}

///|
fn is_ascii_digit(ch : Char) -> Bool {
  ch >= '0' && ch <= '9'
}

///|
/// Check whether a lowercase ASCII identifier is an ANSI SQL or SQLite 3 reserved keyword.
fn is_reserved_sql_keyword(lower : String) -> Bool {
  match lower {
    "abort"
    | "action"
    | "add"
    | "after"
    | "all"
    | "alter"
    | "always"
    | "analyze"
    | "and"
    | "any"
    | "array"
    | "as"
    | "asc"
    | "attach"
    | "autoincrement"
    | "before"
    | "begin"
    | "between"
    | "bigint"
    | "binary"
    | "blob"
    | "boolean"
    | "both"
    | "by"
    | "cascade"
    | "case"
    | "cast"
    | "char"
    | "character"
    | "check"
    | "collate"
    | "column"
    | "commit"
    | "conflict"
    | "constraint"
    | "create"
    | "cross"
    | "cube"
    | "current"
    | "current_date"
    | "current_time"
    | "current_timestamp"
    | "current_user"
    | "database"
    | "date"
    | "day"
    | "decimal"
    | "default"
    | "deferrable"
    | "deferred"
    | "delete"
    | "desc"
    | "detach"
    | "distinct"
    | "do"
    | "double"
    | "drop"
    | "each"
    | "else"
    | "end"
    | "escape"
    | "except"
    | "exclude"
    | "exclusive"
    | "exists"
    | "explain"
    | "extract"
    | "fail"
    | "false"
    | "fetch"
    | "filter"
    | "first"
    | "float"
    | "following"
    | "for"
    | "foreign"
    | "from"
    | "full"
    | "generated"
    | "glob"
    | "grant"
    | "group"
    | "grouping"
    | "groups"
    | "having"
    | "hour"
    | "if"
    | "ignore"
    | "immediate"
    | "in"
    | "index"
    | "indexed"
    | "initially"
    | "inner"
    | "insert"
    | "instead"
    | "int"
    | "integer"
    | "intersect"
    | "interval"
    | "into"
    | "is"
    | "isnull"
    | "join"
    | "key"
    | "last"
    | "lateral"
    | "leading"
    | "left"
    | "like"
    | "limit"
    | "localtime"
    | "localtimestamp"
    | "match"
    | "materialized"
    | "merge"
    | "minute"
    | "month"
    | "natural"
    | "next"
    | "no"
    | "not"
    | "nothing"
    | "notnull"
    | "null"
    | "nulls"
    | "numeric"
    | "of"
    | "offset"
    | "on"
    | "only"
    | "or"
    | "order"
    | "others"
    | "outer"
    | "over"
    | "partition"
    | "percent"
    | "plan"
    | "position"
    | "pragma"
    | "preceding"
    | "primary"
    | "qualify"
    | "query"
    | "raise"
    | "range"
    | "real"
    | "recursive"
    | "references"
    | "regexp"
    | "reindex"
    | "release"
    | "rename"
    | "replace"
    | "restrict"
    | "returning"
    | "revoke"
    | "right"
    | "rollback"
    | "rollup"
    | "row"
    | "rows"
    | "savepoint"
    | "second"
    | "select"
    | "session_user"
    | "set"
    | "sets"
    | "smallint"
    | "some"
    | "substring"
    | "table"
    | "temp"
    | "temporary"
    | "then"
    | "ties"
    | "time"
    | "timestamp"
    | "to"
    | "trailing"
    | "transaction"
    | "trigger"
    | "true"
    | "unbounded"
    | "union"
    | "unique"
    | "update"
    | "user"
    | "using"
    | "vacuum"
    | "values"
    | "varchar"
    | "view"
    | "virtual"
    | "when"
    | "where"
    | "window"
    | "with"
    | "within"
    | "without"
    | "year" => true
    _ => false
  }
}

///|
/// Check whether `name` can be emitted unquoted as a bare SQL identifier:
/// strictly `[a-z_][a-z0-9_]*` and not an ANSI/SQLite reserved keyword.
fn is_bare_safe_ident(name : String) -> Bool {
  if name.is_empty() {
    return false
  }
  let mut first = true
  for ch in name {
    if first {
      if !is_ascii_lower(ch) && ch != '_' {
        return false
      }
      first = false
    } else if !is_ascii_lower(ch) && !is_ascii_digit(ch) && ch != '_' {
      return false
    }
  }
  !is_reserved_sql_keyword(name)
}

///|
/// Safely format a SQL identifier using double quotes (`"..."` with internal `"` doubled)
/// whenever required by characters, case, control bytes, injection payloads, or reserved words.
/// Rejects empty identifiers and identifiers containing NUL bytes (`\u{0000}`).
fn quote_ident(name : String, span : @syntax.Span) -> Result[String, SqlError] {
  if name.is_empty() {
    return Err(
      SqlError::new(InvalidIdentifier, "SQL identifier cannot be empty", span),
    )
  }
  for ch in name {
    if ch == '\u{0000}' {
      return Err(
        SqlError::new(
          InvalidIdentifier,
          "SQL identifier cannot contain NUL byte (\\u0000)",
          span,
        ),
      )
    }
  }
  if is_bare_safe_ident(name) {
    return Ok(name)
  }
  let sb = StringBuilder()
  sb.write_char('"')
  for ch in name {
    if ch == '"' {
      sb.write_string("\"\"")
    } else {
      sb.write_char(ch)
    }
  }
  sb.write_char('"')
  Ok(sb.to_string())
}

///|
/// Safely format a dotted SQL table path (e.g. `["public", "employees"]`).
fn quote_table_path(
  parts : Array[String],
  span : @syntax.Span,
) -> Result[String, SqlError] {
  if parts.is_empty() {
    return Err(
      SqlError::new(InvalidIdentifier, "SQL table path cannot be empty", span),
    )
  }
  let sb = StringBuilder()
  for i in 0..<parts.length() {
    if i > 0 {
      sb.write_char('.')
    }
    match quote_ident(parts[i], span) {
      Ok(q) => sb.write_string(q)
      Err(e) => return Err(e)
    }
  }
  Ok(sb.to_string())
}

///|
/// Escape a NUL-free string as a single-quoted SQL string literal (`'...'` with `'` -> `''`).
fn quote_simple_sql_string(s : String) -> String {
  let sb = StringBuilder()
  sb.write_char('\'')
  for ch in s {
    if ch == '\'' {
      sb.write_string("''")
    } else {
      sb.write_char(ch)
    }
  }
  sb.write_char('\'')
  sb.to_string()
}

///|
/// Check whether a string contains a NUL byte (`\u{0000}`).
fn contains_nul(s : String) -> Bool {
  for ch in s {
    if ch == '\u{0000}' {
      return true
    }
  }
  false
}

///|
/// Format a SQL string literal safely for the target dialect.
/// Single quotes are doubled (`''`). Strings containing NUL (`\u{0000}`) are split into
/// `'...' || CHAR(0) || '...'` in `Dialect::Sqlite` and rejected with `UnsupportedExpression`
/// in `Dialect::Generic`.
fn quote_string_literal(
  s : String,
  dialect : Dialect,
  span : @syntax.Span,
) -> Result[(String, Bool), SqlError] {
  if !contains_nul(s) {
    return Ok((quote_simple_sql_string(s), false))
  }
  match dialect {
    Generic =>
      Err(
        SqlError::new(
          UnsupportedExpression,
          "string literal containing NUL byte (\\u0000) is not supported in `sql.generic`",
          span,
          hint="use `sql.sqlite` or remove NUL bytes from string literals",
        ),
      )
    Sqlite => {
      let pieces : Array[String] = []
      let cur = StringBuilder()
      let mut has_cur = false
      for ch in s {
        if ch == '\u{0000}' {
          if has_cur {
            pieces.push(quote_simple_sql_string(cur.to_string()))
            cur.reset()
            has_cur = false
          }
          pieces.push("CHAR(0)")
        } else {
          cur.write_char(ch)
          has_cur = true
        }
      }
      if has_cur {
        pieces.push(quote_simple_sql_string(cur.to_string()))
      }
      if pieces.length() == 1 {
        Ok((pieces[0], false))
      } else {
        let out = StringBuilder()
        for i in 0..<pieces.length() {
          if i > 0 {
            out.write_string(" || ")
          }
          out.write_string(pieces[i])
        }
        Ok((out.to_string(), true))
      }
    }
  }
}

///|
/// Validate a PRQL `$param` name (non-empty ASCII identifier `[A-Za-z_][A-Za-z0-9_]*` or digits).
fn validate_param_name(
  name : String,
  span : @syntax.Span,
) -> Result[String, SqlError] {
  if name.is_empty() {
    return Err(
      SqlError::new(InvalidIdentifier, "parameter name cannot be empty", span),
    )
  }
  for ch in name {
    let ok = (ch >= 'a' && ch <= 'z') ||
      (ch >= 'A' && ch <= 'Z') ||
      (ch >= '0' && ch <= '9') ||
      ch == '_'
    if !ok {
      return Err(
        SqlError::new(
          InvalidIdentifier,
          "invalid SQL parameter name `$\{name}`",
          span,
        ),
      )
    }
  }
  Ok("$" + name)
}

///|
/// Parse a non-negative decimal integer parameter inside a parameterized SQL type
/// (e.g. `64` in `VARCHAR(64)`). Rejects empty, negative, non-digit, or huge values.
fn parse_type_param_uint(raw : String) -> Int32? {
  let trimmed = trim_ascii_ws(raw)
  if trimmed.is_empty() || trimmed.length() > 6 {
    return None
  }
  let mut acc : Int32 = 0
  for ch in trimmed {
    if !is_ascii_digit(ch) {
      return None
    }
    acc = acc * 10 + (ch.to_int() - '0'.to_int())
  }
  Some(acc)
}

///|
/// Validate and map a PRQL `as <type>` cast target into a safe SQL type name.
/// Prevents SQL injection from arbitrary strings in `Cast(expr, ty_name)` by
/// strictly whitelisting primitive PRQL/SQL types and lexically validating
/// parameterized SQL types such as `VARCHAR(64)` and `DECIMAL(10, 2)`.
fn map_cast_type(
  raw_ty : String,
  dialect : Dialect,
  span : @syntax.Span,
) -> Result[String, SqlError] {
  if contains_nul(raw_ty) {
    return Err(
      SqlError::new(
        InvalidIdentifier,
        "cast type name cannot contain NUL byte (\\u0000)",
        span,
      ),
    )
  }
  let trimmed = trim_ascii_ws(raw_ty)
  if trimmed.is_empty() {
    return Err(
      SqlError::new(InvalidIdentifier, "cast type name cannot be empty", span),
    )
  }
  let lower = ascii_to_lower(trimmed)
  // 1. Whitelisted primitive & multi-word SQL types
  let simple_mapped : String? = match lower {
    "int" | "int32" =>
      Some(
        match dialect {
          Generic => "INT"
          Sqlite => "INTEGER"
        },
      )
    "integer" => Some("INTEGER")
    "int64" | "bigint" =>
      Some(
        match dialect {
          Generic => "BIGINT"
          Sqlite => "INTEGER"
        },
      )
    "int16" | "smallint" =>
      Some(
        match dialect {
          Generic => "SMALLINT"
          Sqlite => "INTEGER"
        },
      )
    "int8" | "tinyint" =>
      Some(
        match dialect {
          Generic => "SMALLINT"
          Sqlite => "INTEGER"
        },
      )
    "float" | "float32" =>
      Some(
        match dialect {
          Generic => "FLOAT"
          Sqlite => "REAL"
        },
      )
    "float64" | "double" | "double precision" =>
      Some(
        match dialect {
          Generic => "DOUBLE PRECISION"
          Sqlite => "REAL"
        },
      )
    "real" => Some("REAL")
    "text" | "string" => Some("TEXT")
    "varchar" =>
      Some(
        match dialect {
          Generic => "VARCHAR"
          Sqlite => "TEXT"
        },
      )
    "char" | "character" =>
      Some(
        match dialect {
          Generic => "CHAR"
          Sqlite => "TEXT"
        },
      )
    "bool" | "boolean" =>
      Some(
        match dialect {
          Generic => "BOOLEAN"
          Sqlite => "INTEGER"
        },
      )
    "numeric" => Some("NUMERIC")
    "decimal" =>
      Some(
        match dialect {
          Generic => "DECIMAL"
          Sqlite => "NUMERIC"
        },
      )
    "blob" | "bytes" => Some("BLOB")
    "date" =>
      Some(
        match dialect {
          Generic => "DATE"
          Sqlite => "TEXT"
        },
      )
    "time" =>
      Some(
        match dialect {
          Generic => "TIME"
          Sqlite => "TEXT"
        },
      )
    "timestamp" =>
      Some(
        match dialect {
          Generic => "TIMESTAMP"
          Sqlite => "TEXT"
        },
      )
    _ => None
  }
  match simple_mapped {
    Some(mapped) => return Ok(mapped)
    None => ()
  }
  // 2. Strictly validated parameterized SQL types: BASE(N) or BASE(P, S)
  let chars : Array[Char] = []
  for ch in lower {
    chars.push(ch)
  }
  let mut lparen : Int32 = -1
  let mut rparen : Int32 = -1
  for i in 0..<chars.length() {
    if chars[i] == '(' {
      if lparen != -1 {
        return Err(
          SqlError::new(
            InvalidIdentifier,
            "invalid SQL cast type `\{raw_ty}`",
            span,
          ),
        )
      }
      lparen = i
    } else if chars[i] == ')' {
      if rparen != -1 {
        return Err(
          SqlError::new(
            InvalidIdentifier,
            "invalid SQL cast type `\{raw_ty}`",
            span,
          ),
        )
      }
      rparen = i
    }
  }
  if lparen <= 0 || rparen != chars.length() - 1 || rparen <= lparen + 1 {
    return Err(
      SqlError::new(
        InvalidIdentifier,
        "invalid or unsupported SQL cast type `\{raw_ty}`",
        span,
        hint="use a standard PRQL/SQL type such as `int`, `float`, `text`, `bool`, `VARCHAR(64)`, or `DECIMAL(10, 2)`",
      ),
    )
  }
  let base_sb = StringBuilder()
  for i in 0..<lparen {
    base_sb.write_char(chars[i])
  }
  let base = trim_ascii_ws(base_sb.to_string())
  let args_sb = StringBuilder()
  for i in (lparen + 1)..<rparen {
    args_sb.write_char(chars[i])
  }
  let args_str = args_sb.to_string()
  let parts : Array[String] = []
  let cur = StringBuilder()
  for ch in args_str {
    if ch == ',' {
      parts.push(cur.to_string())
      cur.reset()
    } else {
      cur.write_char(ch)
    }
  }
  parts.push(cur.to_string())
  match parts {
    [p0] =>
      match parse_type_param_uint(p0) {
        Some(n) => {
          let allowed_1 = match base {
            "varchar"
            | "nvarchar"
            | "char"
            | "nchar"
            | "character"
            | "varbinary"
            | "binary"
            | "bit"
            | "float"
            | "decimal"
            | "numeric" => n >= 1
            "time" | "timestamp" => n >= 0 && n <= 9
            _ => false
          }
          if !allowed_1 {
            return Err(
              SqlError::new(
                InvalidIdentifier,
                "invalid parameterized SQL cast type `\{raw_ty}`",
                span,
              ),
            )
          }
          Ok("\{ascii_to_upper(base)}(\{n})")
        }
        None =>
          Err(
            SqlError::new(
              InvalidIdentifier,
              "invalid type parameter in SQL cast type `\{raw_ty}`",
              span,
            ),
          )
      }
    [p0, p1] =>
      match (parse_type_param_uint(p0), parse_type_param_uint(p1)) {
        (Some(precision), Some(scale)) =>
          if (base == "decimal" || base == "numeric") &&
            precision >= 1 &&
            scale >= 0 &&
            scale <= precision {
            Ok("\{ascii_to_upper(base)}(\{precision}, \{scale})")
          } else {
            Err(
              SqlError::new(
                InvalidIdentifier,
                "invalid precision/scale in SQL cast type `\{raw_ty}`",
                span,
              ),
            )
          }
        _ =>
          Err(
            SqlError::new(
              InvalidIdentifier,
              "invalid type parameters in SQL cast type `\{raw_ty}`",
              span,
            ),
          )
      }
    _ =>
      Err(
        SqlError::new(
          InvalidIdentifier,
          "invalid parameterized SQL cast type `\{raw_ty}`",
          span,
        ),
      )
  }
}
