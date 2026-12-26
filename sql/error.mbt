///|
/// Machine-readable diagnostic codes emitted by the PRQL-to-SQL backend.
#derive(Eq, Debug)
pub(all) enum SqlErrorCode {
  UnsupportedDialect
  UnsupportedTransform
  UnsupportedExpression
  UnsupportedFeature
  CteLimitExceeded
  OutputTooLarge
  InvalidIr
  InvalidTakeRange
  InvalidIdentifier
  /// Two distinct visible output columns collide under SQLite's ASCII
  /// case-insensitive identifier comparison and cannot be addressed independently.
  TargetIdentifierCollision
  /// An open wildcard would keep an existing field visible ahead of a newly
  /// overwritten field of the same name; the target cannot safely express both
  /// without knowing the relation's complete field set.
  SchemaRequiredForOverwrite
  /// Strict open-output mode cannot prove that explicit output columns do not
  /// collide with hidden fields of an open wildcard (or with another open
  /// wildcard's hidden fields).
  UnprovenOpenOutput
}

///|
/// Return the canonical snake_case string name for a `SqlErrorCode`.
pub fn SqlErrorCode::as_str(self : SqlErrorCode) -> String {
  match self {
    UnsupportedDialect => "unsupported_dialect"
    UnsupportedTransform => "unsupported_transform"
    UnsupportedExpression => "unsupported_expression"
    UnsupportedFeature => "unsupported_feature"
    CteLimitExceeded => "cte_limit_exceeded"
    OutputTooLarge => "output_too_large"
    InvalidIr => "invalid_ir"
    InvalidTakeRange => "invalid_take_range"
    InvalidIdentifier => "invalid_identifier"
    TargetIdentifierCollision => "target_identifier_collision"
    SchemaRequiredForOverwrite => "schema_required_for_overwrite"
    UnprovenOpenOutput => "unproven_open_output"
  }
}

///|
/// Structured SQL code-generation diagnostic with UTF-8 byte span and optional hint.
#derive(Eq, Debug)
pub(all) struct SqlError {
  code : SqlErrorCode
  message : String
  span : @syntax.Span
  hint : String?
}

///|
/// Construct a `SqlError` diagnostic.
pub fn SqlError::new(
  code : SqlErrorCode,
  message : String,
  span : @syntax.Span,
  hint? : String,
) -> SqlError {
  { code, message, span, hint, }
}

///|
/// Extract a 1-based line from `source` without its trailing newline.
fn extract_line(source : String, target_line : Int32) -> String {
  let sb = StringBuilder()
  let mut line : Int32 = 1
  for ch in source {
    if ch == '\n' {
      if line == target_line {
        break
      }
      line += 1
    } else if ch != '\r' && line == target_line {
      sb.write_char(ch)
    }
  }
  sb.to_string()
}

///|
/// Render a human-readable diagnostic with 1-based line/column coordinates and caret underline.
/// Safe against empty source strings, `Span(0, 0)`, negative offsets, and reversed or out-of-bounds spans.
pub fn SqlError::render(self : SqlError, source : String) -> String {
  let safe_start : Int32 = if self.span.start < 0 { 0 } else { self.span.start }
  let safe_end : Int32 = if self.span.end < safe_start {
    safe_start
  } else {
    self.span.end
  }
  let start_pos = @syntax.position_at(source, safe_start)
  let end_pos = @syntax.position_at(source, safe_end)
  let start_line : Int32 = if start_pos.line < 1 { 1 } else { start_pos.line }
  let start_col : Int32 = if start_pos.column < 1 {
    1
  } else {
    start_pos.column
  }
  let line_text = extract_line(source, start_line)
  let line_num = start_line.to_string()
  let pad = StringBuilder()
  for _ in 0..<line_num.length() {
    pad.write_char(' ')
  }
  let gutter_pad = pad.to_string()
  let caret_pad = StringBuilder()
  for _ in 1..<start_col {
    caret_pad.write_char(' ')
  }
  let caret_len : Int32 = if end_pos.line == start_line &&
    end_pos.column > start_col {
    end_pos.column - start_col
  } else {
    1
  }
  let carets = StringBuilder()
  carets.write_char('^')
  for _ in 1..<caret_len {
    carets.write_char('~')
  }
  let out = StringBuilder()
  out.write_string("error[")
  out.write_string(self.code.as_str())
  out.write_string("]: ")
  out.write_string(self.message)
  out.write_string("\n ")
  out.write_string(gutter_pad)
  out.write_string("--> line ")
  out.write_string(line_num)
  out.write_string(", column ")
  out.write_string(start_col.to_string())
  out.write_string("\n ")
  out.write_string(gutter_pad)
  out.write_string(" |\n ")
  out.write_string(line_num)
  out.write_string(" | ")
  out.write_string(line_text)
  out.write_string("\n ")
  out.write_string(gutter_pad)
  out.write_string(" | ")
  out.write_string(caret_pad.to_string())
  out.write_string(carets.to_string())
  match self.hint {
    Some(h) => {
      out.write_string("\n ")
      out.write_string(gutter_pad)
      out.write_string(" = hint: ")
      out.write_string(h)
    }
    None => ()
  }
  out.to_string()
}

///|
fn write_json_string(sb : StringBuilder, s : String) -> Unit {
  sb.write_char('"')
  for ch in s {
    let code : Int32 = ch.to_int()
    match ch {
      '"' => sb.write_string("\\\"")
      '\\' => sb.write_string("\\\\")
      '\n' => sb.write_string("\\n")
      '\r' => sb.write_string("\\r")
      '\t' => sb.write_string("\\t")
      '\b' => sb.write_string("\\b")
      '\u{000C}' => sb.write_string("\\f")
      _ if code < 0x20 => {
        let hi = (code >> 4) & 0xF
        let lo = code & 0xF
        let hex_digit = fn(d : Int32) -> Char {
          if d < 10 {
            ('0'.to_int() + d).unsafe_to_char()
          } else {
            ('a'.to_int() + d - 10).unsafe_to_char()
          }
        }
        sb.write_string("\\u00")
        sb.write_char(hex_digit(hi))
        sb.write_char(hex_digit(lo))
      }
      _ => sb.write_char(ch)
    }
  }
  sb.write_char('"')
}

///|
/// Serialize a `SqlError` diagnostic into deterministic JSON (`{code, message, span, hint}`).
pub fn SqlError::to_json(self : SqlError) -> String {
  let sb = StringBuilder()
  sb.write_string("{\"code\":")
  write_json_string(sb, self.code.as_str())
  sb.write_string(",\"message\":")
  write_json_string(sb, self.message)
  sb.write_string(",\"span\":{\"start\":")
  sb.write_string(self.span.start.to_string())
  sb.write_string(",\"end\":")
  sb.write_string(self.span.end.to_string())
  sb.write_string("},\"hint\":")
  match self.hint {
    Some(h) => write_json_string(sb, h)
    None => sb.write_string("null")
  }
  sb.write_char('}')
  sb.to_string()
}
