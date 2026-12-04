///|
/// Byte-offset span in UTF-8 encoded PRQL source text (`start` inclusive, `end` exclusive).
#derive(Eq, Debug)
pub(all) struct Span {
  start : Int32
  end : Int32
}

///|
pub fn Span::new(start : Int32, end : Int32) -> Span {
  { start, end, }
}

///|
pub fn Span::empty(offset : Int32) -> Span {
  { start: offset, end: offset, }
}

///|
pub fn Span::merge(self : Span, other : Span) -> Span {
  let start = if self.start < other.start { self.start } else { other.start }
  let end = if self.end > other.end { self.end } else { other.end }
  { start, end, }
}

///|
pub fn Span::len(self : Span) -> Int32 {
  if self.end > self.start {
    self.end - self.start
  } else {
    0
  }
}

///|
pub fn Span::to_string(self : Span) -> String {
  "\{self.start}..\{self.end}"
}

///|
/// 1-based line and column position within source text.
#derive(Eq, Debug)
pub(all) struct Position {
  line : Int32
  column : Int32
}

///|
pub fn Position::new(line : Int32, column : Int32) -> Position {
  { line, column, }
}

///|
/// Safety and resource guardrails for lexing and parsing untrusted PRQL inputs.
#derive(Eq, Debug)
pub(all) struct ParseLimits {
  max_source_bytes : Int32
  max_tokens : Int32
  max_ast_nodes : Int32
  max_parse_depth : Int32
}

///|
pub fn ParseLimits::default() -> ParseLimits {
  {
    max_source_bytes: 1_048_576,
    max_tokens: 100_000,
    max_ast_nodes: 100_000,
    max_parse_depth: 128,
  }
}

///|
/// Machine-readable diagnostic codes emitted by the PRQL lexer and parser.
#derive(Eq, Debug)
pub(all) enum SyntaxErrorCode {
  SourceTooLarge
  TooManyTokens
  TooManyAstNodes
  ParseDepthExceeded
  UnterminatedString
  UnterminatedInterpolation
  UnterminatedBacktickIdent
  InvalidEscape
  InvalidNumber
  InvalidDateTime
  InvalidAnnotation
  InvalidCharacter
  UnexpectedToken
  ExpectedToken
  InvalidStatement
  InvalidFunctionParam
  InvalidCaseBranch
  InvalidRange
  InvalidPipe
}

///|
pub fn SyntaxErrorCode::as_str(self : SyntaxErrorCode) -> String {
  match self {
    SourceTooLarge => "source_too_large"
    TooManyTokens => "too_many_tokens"
    TooManyAstNodes => "too_many_ast_nodes"
    ParseDepthExceeded => "parse_depth_exceeded"
    UnterminatedString => "unterminated_string"
    UnterminatedInterpolation => "unterminated_interpolation"
    UnterminatedBacktickIdent => "unterminated_backtick_ident"
    InvalidEscape => "invalid_escape"
    InvalidNumber => "invalid_number"
    InvalidDateTime => "invalid_date_time"
    InvalidAnnotation => "invalid_annotation"
    InvalidCharacter => "invalid_character"
    UnexpectedToken => "unexpected_token"
    ExpectedToken => "expected_token"
    InvalidStatement => "invalid_statement"
    InvalidFunctionParam => "invalid_function_param"
    InvalidCaseBranch => "invalid_case_branch"
    InvalidRange => "invalid_range"
    InvalidPipe => "invalid_pipe"
  }
}

///|
/// Structured lexical or syntactic diagnostic with exact UTF-8 byte span.
#derive(Eq, Debug)
pub(all) struct SyntaxError {
  code : SyntaxErrorCode
  message : String
  span : Span
  hint : String?
}

///|
pub fn SyntaxError::new(
  code : SyntaxErrorCode,
  message : String,
  span : Span,
  hint? : String,
) -> SyntaxError {
  { code, message, span, hint, }
}

///|
/// UTF-8 byte length of a single Unicode scalar value.
fn char_utf8_len(ch : Char) -> Int32 {
  let code = ch.to_int()
  if code <= 0x7F {
    1
  } else if code <= 0x7FF {
    2
  } else if code <= 0xFFFF {
    3
  } else {
    4
  }
}

///|
/// Compute the 1-based `(line, column)` position for a UTF-8 byte offset in `source`.
pub fn position_at(source : String, byte_offset : Int32) -> Position {
  let target = if byte_offset < 0 { 0 } else { byte_offset }
  let mut line = 1
  let mut col = 1
  let mut offset = 0
  for ch in source {
    if offset >= target {
      break
    }
    offset += char_utf8_len(ch)
    if ch == '\n' {
      line += 1
      col = 1
    } else if ch != '\r' {
      col += 1
    }
  }
  { line, column: col, }
}

///|
/// Extract a 1-based line from `source` without its trailing newline.
fn extract_line(source : String, target_line : Int32) -> String {
  let sb = StringBuilder()
  let mut line = 1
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
/// Render a human-readable diagnostic with line/column coordinates and caret underline.
pub fn SyntaxError::render(self : SyntaxError, source : String) -> String {
  let start_pos = position_at(source, self.span.start)
  let end_pos = position_at(source, self.span.end)
  let line_text = extract_line(source, start_pos.line)
  let line_num = start_pos.line.to_string()
  let pad = StringBuilder()
  for _ in 0..<line_num.length() {
    pad.write_char(' ')
  }
  let gutter_pad = pad.to_string()
  let caret_pad = StringBuilder()
  for _ in 1..<start_pos.column {
    caret_pad.write_char(' ')
  }
  let caret_len = if end_pos.line == start_pos.line &&
    end_pos.column > start_pos.column {
    end_pos.column - start_pos.column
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
  out.write_string(start_pos.line.to_string())
  out.write_string(", column ")
  out.write_string(start_pos.column.to_string())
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
