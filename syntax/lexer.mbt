///|
priv struct Lexer {
  chars : Array[Char]
  byte_offsets : Array[Int32]
  limits : ParseLimits
  mut idx : Int32
  mut line : Int32
  mut has_token_on_line : Bool
  mut token_budget_used : Int32
  tokens : Array[Token]
  comments : Array[Comment]
}

///|
fn is_ascii_digit(ch : Char) -> Bool {
  ch >= '0' && ch <= '9'
}

///|
fn is_hex_digit(ch : Char) -> Bool {
  (ch >= '0' && ch <= '9') ||
  (ch >= 'a' && ch <= 'f') ||
  (ch >= 'A' && ch <= 'F')
}

///|
fn is_ascii_alpha(ch : Char) -> Bool {
  (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z')
}

///|
fn is_ident_start(ch : Char) -> Bool {
  let code = ch.to_int()
  is_ascii_alpha(ch) || ch == '_' || code >= 0x80
}

///|
fn is_ident_continue(ch : Char) -> Bool {
  is_ident_start(ch) || is_ascii_digit(ch)
}

///|
fn is_interval_unit(unit : String) -> Bool {
  match unit {
    "microsecond"
    | "microseconds"
    | "millisecond"
    | "milliseconds"
    | "second"
    | "seconds"
    | "minute"
    | "minutes"
    | "hour"
    | "hours"
    | "day"
    | "days"
    | "week"
    | "weeks"
    | "month"
    | "months"
    | "quarter"
    | "quarters"
    | "year"
    | "years" => true
    _ => false
  }
}

///|
fn is_horizontal_space(ch : Char) -> Bool {
  ch == ' ' || ch == '\t'
}

///|
fn Lexer::from_source(
  source : String,
  limits : ParseLimits,
  base_offset : Int32,
  initial_tokens~ : Int32 = 0,
) -> Result[Lexer, SyntaxError] {
  if source.length() > limits.max_source_bytes {
    return Err(
      SyntaxError::new(
        SourceTooLarge,
        "source size exceeds limit of \{limits.max_source_bytes} bytes",
        Span::new(base_offset, base_offset),
      ),
    )
  }
  let chars : Array[Char] = []
  let byte_offsets : Array[Int32] = [base_offset]
  let mut offset = base_offset
  for ch in source {
    chars.push(ch)
    offset += char_utf8_len(ch)
    if offset - base_offset > limits.max_source_bytes {
      return Err(
        SyntaxError::new(
          SourceTooLarge,
          "source UTF-8 size exceeds limit of \{limits.max_source_bytes} bytes",
          Span::new(base_offset, offset),
        ),
      )
    }
    byte_offsets.push(offset)
  }
  Ok({
    chars,
    byte_offsets,
    limits,
    idx: 0,
    line: 1,
    has_token_on_line: false,
    token_budget_used: initial_tokens,
    tokens: [],
    comments: [],
  })
}

///|
fn Lexer::eof(self : Lexer) -> Bool {
  self.idx >= self.chars.length()
}

///|
fn Lexer::peek(self : Lexer, delta : Int32) -> Char? {
  let pos = self.idx + delta
  if pos >= 0 && pos < self.chars.length() {
    Some(self.chars[pos])
  } else {
    None
  }
}

///|
fn Lexer::advance(self : Lexer) -> Char? {
  if self.idx < self.chars.length() {
    let ch = self.chars[self.idx]
    self.idx += 1
    if ch == '\n' {
      self.line += 1
    }
    Some(ch)
  } else {
    None
  }
}

///|
fn Lexer::current_byte(self : Lexer) -> Int32 {
  self.byte_offsets[self.idx]
}

///|
fn Lexer::slice_chars(
  self : Lexer,
  start_idx : Int32,
  end_idx : Int32,
) -> String {
  let sb = StringBuilder()
  for i in start_idx..<end_idx {
    sb.write_char(self.chars[i])
  }
  sb.to_string()
}

///|
fn Lexer::has_space_after(self : Lexer) -> Bool {
  match self.peek(0) {
    Some(ch) => is_horizontal_space(ch) || ch == '\n' || ch == '\r'
    None => true
  }
}

///|
fn Lexer::push_token(
  self : Lexer,
  kind : TokenKind,
  start_byte : Int32,
  end_byte : Int32,
  tok_line : Int32,
  space_before : Bool,
) -> Result[Unit, SyntaxError] {
  if self.token_budget_used >= self.limits.max_tokens {
    return Err(
      SyntaxError::new(
        TooManyTokens,
        "token count exceeds limit of \{self.limits.max_tokens}",
        Span::new(start_byte, end_byte),
      ),
    )
  }
  self.token_budget_used += 1
  let space_after = self.has_space_after()
  self.tokens.push({
    kind,
    span: Span::new(start_byte, end_byte),
    line: tok_line,
    space_before,
    space_after,
  })
  match kind {
    Newline => self.has_token_on_line = false
    _ => self.has_token_on_line = true
  }
  Ok(())
}

///|
fn parse_hex_value(s : String) -> Int32? {
  if s.is_empty() {
    return None
  }
  let mut acc = 0
  for ch in s {
    let digit = if ch >= '0' && ch <= '9' {
      ch.to_int() - '0'.to_int()
    } else if ch >= 'a' && ch <= 'f' {
      10 + ch.to_int() - 'a'.to_int()
    } else if ch >= 'A' && ch <= 'F' {
      10 + ch.to_int() - 'A'.to_int()
    } else {
      return None
    }
    if acc > 0x10FFFF {
      return None
    }
    acc = acc * 16 + digit
  }
  Some(acc)
}

///|
fn Lexer::read_escape(
  self : Lexer,
  escape_start_byte : Int32,
) -> Result[Char, SyntaxError] {
  match self.advance() {
    Some('n') => Ok('\n')
    Some('r') => Ok('\r')
    Some('t') => Ok('\t')
    Some('b') => Ok('\b')
    Some('f') => Ok('\u{000C}')
    Some('\\') => Ok('\\')
    Some('"') => Ok('"')
    Some('\'') => Ok('\'')
    Some('0') => Ok('\u{0000}')
    Some('u') => {
      if self.peek(0) != Some('{') {
        return Err(
          SyntaxError::new(
            InvalidEscape,
            "expected `{` after `\\u` in unicode escape",
            Span::new(escape_start_byte, self.current_byte()),
          ),
        )
      }
      let _ = self.advance()
      let hex_start = self.idx
      while !self.eof() {
        match self.peek(0) {
          Some('}') => break
          Some(c) if is_hex_digit(c) => {
            let _ = self.advance()
          }
          _ =>
            return Err(
              SyntaxError::new(
                InvalidEscape,
                "invalid hex digit in unicode escape sequence",
                Span::new(escape_start_byte, self.current_byte()),
              ),
            )
        }
      }
      if self.peek(0) != Some('}') {
        return Err(
          SyntaxError::new(
            InvalidEscape,
            "unterminated unicode escape sequence",
            Span::new(escape_start_byte, self.current_byte()),
          ),
        )
      }
      let hex_str = self.slice_chars(hex_start, self.idx)
      let _ = self.advance()
      match parse_hex_value(hex_str) {
        Some(code) =>
          match code.to_char() {
            Some(ch) => Ok(ch)
            None =>
              Err(
                SyntaxError::new(
                  InvalidEscape,
                  "unicode scalar out of range: `\\u{\{hex_str}}`",
                  Span::new(escape_start_byte, self.current_byte()),
                ),
              )
          }
        None =>
          Err(
            SyntaxError::new(
              InvalidEscape,
              "empty or invalid unicode escape sequence",
              Span::new(escape_start_byte, self.current_byte()),
            ),
          )
      }
    }
    Some(other) =>
      Err(
        SyntaxError::new(
          InvalidEscape,
          "unknown escape sequence `\\\{other}`",
          Span::new(escape_start_byte, self.current_byte()),
        ),
      )
    None =>
      Err(
        SyntaxError::new(
          UnterminatedString,
          "unterminated escape sequence at end of input",
          Span::new(escape_start_byte, self.current_byte()),
        ),
      )
  }
}

///|
/// Read opening quote count for PRQL single-, double-, or multi-quote strings.
/// `""` (2 quotes) is an empty string, while `"""..."""` (3+ quotes) is a multi-quote delimiter.
fn Lexer::read_open_quotes(self : Lexer, quote : Char) -> (Int32, Bool) {
  let mut count = 0
  while self.peek(count) == Some(quote) {
    count += 1
  }
  if count == 2 {
    // Empty single-quoted or double-quoted string: "" or ''
    let _ = self.advance()
    let _ = self.advance()
    (1, true)
  } else {
    for _ in 0..<count {
      let _ = self.advance()
    }
    (count, false)
  }
}

///|
fn Lexer::lex_plain_or_raw_string(
  self : Lexer,
  start_byte : Int32,
  quote : Char,
  is_raw : Bool,
) -> Result[String, SyntaxError] {
  let (delim_len, is_empty) = self.read_open_quotes(quote)
  if is_empty {
    return Ok("")
  }
  let sb = StringBuilder()
  while !self.eof() {
    match self.peek(0) {
      Some(ch) if ch == quote => {
        let mut run_len : Int32 = 0
        while run_len < delim_len && self.peek(run_len) == Some(quote) {
          run_len += 1
        }
        if run_len == delim_len {
          for _ in 0..<delim_len {
            let _ = self.advance()
          }
          return Ok(sb.to_string())
        }
        for _ in 0..<run_len {
          let _ = self.advance()
          sb.write_char(quote)
        }
      }
      Some('\\') if !is_raw => {
        let esc_byte = self.current_byte()
        let _ = self.advance()
        match self.read_escape(esc_byte) {
          Ok(ch) => sb.write_char(ch)
          Err(e) => return Err(e)
        }
      }
      Some(ch) => {
        let _ = self.advance()
        sb.write_char(ch)
      }
      None => break
    }
  }
  Err(
    SyntaxError::new(
      UnterminatedString,
      "unterminated string literal",
      Span::new(start_byte, self.current_byte()),
    ),
  )
}

///|
fn is_interp_whitespace(ch : Char) -> Bool {
  ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n'
}

///|
/// Scan an interpolation and find its optional top-level format specifier.
/// Maintains explicit forward token state in expression mode (ignoring whitespace
/// and `#` line comments, and excluding keyword binary operators like `in`) so
/// named arguments (`func side:left`, `fn `into`:3`) are distinguished cleanly
/// from format specifiers (`a + b:%H`, `a in b:%H`, `a + # comment\n b:%H`, `ts:#04d`).
fn Lexer::lex_interpolation(
  self : Lexer,
  nested_strings : Int32,
) -> Result[RawInterpolatePart, SyntaxError] {
  let start_byte = self.current_byte()
  let _ = self.advance() // consume '{'
  let expr_byte = self.current_byte()
  let expr_start = self.idx
  let mut brace_depth = 1
  let mut paren_depth = 0
  let mut bracket_depth = 0
  let mut format_start : Int32? = None
  let mut quoted_arg_colon : Int32? = None
  let mut prev_tok_can_precede_named_arg = false
  let mut saw_ws_since_prev_tok = false
  while self.peek(0) is Some(ch) {
    // Once a top-level format specifier `:` has been entered, scan format text
    // verbatim (preserving extra `:`, `#`, quotes, etc.) until the matching `}`.
    if format_start is Some(fmt_idx) {
      match ch {
        '{' => {
          brace_depth += 1
          let _ = self.advance()
        }
        '}' => {
          brace_depth -= 1
          if brace_depth == 0 {
            let end = self.idx
            let _ = self.advance()
            return Ok(
              Expr(
                self.slice_chars(expr_start, fmt_idx),
                expr_byte,
                Some(self.slice_chars(fmt_idx + 1, end)),
              ),
            )
          }
          let _ = self.advance()
        }
        _ => {
          let _ = self.advance()
        }
      }
      continue
    }
    if is_interp_whitespace(ch) {
      saw_ws_since_prev_tok = true
      let _ = self.advance()
      continue
    }
    let token_start = self.current_byte()
    let prefix = if (ch == 'r' || ch == 'f' || ch == 's') &&
      (self.peek(1) == Some('"') || self.peek(1) == Some('\'')) {
      let _ = self.advance()
      Some(ch)
    } else {
      None
    }
    match self.peek(0) {
      Some('#') => {
        // Line comment inside expression state: skip until newline/EOF without
        // overwriting `prev_tok_can_precede_named_arg`.
        saw_ws_since_prev_tok = true
        let _ = self.advance()
        while self.peek(0) is Some(c) && c != '\n' && c != '\r' {
          let _ = self.advance()
        }
      }
      Some('"' | '\'' as quote) => {
        if prefix == Some('f') || prefix == Some('s') {
          match
            self.lex_interpolated_string(token_start, quote, nested_strings + 1) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
        } else {
          match
            self.lex_plain_or_raw_string(
              token_start,
              quote,
              prefix == Some('r'),
            ) {
            Ok(_) => ()
            Err(e) if e.code == UnterminatedString => break
            Err(e) => return Err(e)
          }
        }
        prev_tok_can_precede_named_arg = true
        saw_ws_since_prev_tok = false
      }
      Some('`') => {
        let follows_expr = saw_ws_since_prev_tok &&
          prev_tok_can_precede_named_arg
        let _ = self.advance()
        while !self.eof() && self.peek(0) != Some('`') {
          let _ = self.advance()
        }
        let _ = self.advance()
        if follows_expr {
          let mut offset = 0
          while self.peek(offset) is Some(space) && is_horizontal_space(space) {
            offset += 1
          }
          if self.peek(offset) == Some(':') {
            quoted_arg_colon = Some(self.idx + offset)
          }
        }
        prev_tok_can_precede_named_arg = true
        saw_ws_since_prev_tok = false
      }
      Some('{') => {
        brace_depth += 1
        let _ = self.advance()
        prev_tok_can_precede_named_arg = false
        saw_ws_since_prev_tok = false
      }
      Some('}') => {
        brace_depth -= 1
        if brace_depth == 0 {
          let end = self.idx
          let _ = self.advance()
          return Ok(Expr(self.slice_chars(expr_start, end), expr_byte, None))
        }
        let _ = self.advance()
        prev_tok_can_precede_named_arg = true
        saw_ws_since_prev_tok = false
      }
      Some('(') => {
        paren_depth += 1
        let _ = self.advance()
        prev_tok_can_precede_named_arg = false
        saw_ws_since_prev_tok = false
      }
      Some(')') => {
        if paren_depth > 0 {
          paren_depth -= 1
        }
        let _ = self.advance()
        prev_tok_can_precede_named_arg = true
        saw_ws_since_prev_tok = false
      }
      Some('[') => {
        bracket_depth += 1
        let _ = self.advance()
        prev_tok_can_precede_named_arg = false
        saw_ws_since_prev_tok = false
      }
      Some(']') => {
        if bracket_depth > 0 {
          bracket_depth -= 1
        }
        let _ = self.advance()
        prev_tok_can_precede_named_arg = true
        saw_ws_since_prev_tok = false
      }
      Some(':') if brace_depth == 1 && paren_depth == 0 && bracket_depth == 0 => {
        if quoted_arg_colon != Some(self.idx) {
          format_start = Some(self.idx)
        }
        let _ = self.advance()
        prev_tok_can_precede_named_arg = false
        saw_ws_since_prev_tok = false
      }
      Some(c) if is_ident_continue(c) => {
        let word_start = self.idx
        let starts_as_ident = is_ident_start(c)
        let _ = self.advance()
        while self.peek(0) is Some(nc) && is_ident_continue(nc) {
          let _ = self.advance()
        }
        let word = self.slice_chars(word_start, self.idx)
        if brace_depth == 1 &&
          paren_depth == 0 &&
          bracket_depth == 0 &&
          self.peek(0) == Some(':') {
          let is_named_arg = starts_as_ident &&
            saw_ws_since_prev_tok &&
            prev_tok_can_precede_named_arg
          if !is_named_arg {
            format_start = Some(self.idx)
          }
          let _ = self.advance() // consume ':'
          prev_tok_can_precede_named_arg = false
          saw_ws_since_prev_tok = false
        } else {
          // Binary keyword operator `in` cannot precede a named argument (`a in b:%H`).
          prev_tok_can_precede_named_arg = word != "in"
          saw_ws_since_prev_tok = false
        }
      }
      _ => {
        let _ = self.advance()
        prev_tok_can_precede_named_arg = false
        saw_ws_since_prev_tok = false
      }
    }
  }
  Err(
    SyntaxError::new(
      UnterminatedInterpolation,
      "unterminated `{...}` interpolation inside string literal",
      Span::new(start_byte, self.current_byte()),
    ),
  )
}

///|
fn Lexer::lex_interpolated_string(
  self : Lexer,
  start_byte : Int32,
  quote : Char,
  nested_strings : Int32,
) -> Result[Array[RawInterpolatePart], SyntaxError] {
  let max_depth = effective_parse_depth(self.limits.max_parse_depth)
  if nested_strings > max_depth {
    return Err(
      SyntaxError::new(
        ParseDepthExceeded,
        "nesting depth exceeds limit of \{max_depth}",
        Span::new(start_byte, self.current_byte()),
      ),
    )
  }
  let (delim_len, is_empty) = self.read_open_quotes(quote)
  if is_empty {
    return Ok([])
  }
  let parts : Array[RawInterpolatePart] = []
  let lit_sb = StringBuilder()
  while !self.eof() {
    if self.peek(0) == Some(quote) {
      let mut run_len : Int32 = 0
      while run_len < delim_len && self.peek(run_len) == Some(quote) {
        run_len += 1
      }
      if run_len == delim_len {
        for _ in 0..<delim_len {
          let _ = self.advance()
        }
        let trailing = lit_sb.to_string()
        if !trailing.is_empty() {
          parts.push(Literal(trailing))
        }
        return Ok(parts)
      }
      for _ in 0..<run_len {
        let _ = self.advance()
        lit_sb.write_char(quote)
      }
      continue
    }
    match self.peek(0) {
      Some('{') =>
        if self.peek(1) == Some('{') {
          let _ = self.advance()
          let _ = self.advance()
          lit_sb.write_char('{')
        } else {
          let prefix = lit_sb.to_string()
          if !prefix.is_empty() {
            parts.push(Literal(prefix))
            lit_sb.reset()
          }
          match self.lex_interpolation(nested_strings) {
            Ok(part) => parts.push(part)
            Err(e) => return Err(e)
          }
        }
      Some('}') =>
        if self.peek(1) == Some('}') {
          let _ = self.advance()
          let _ = self.advance()
          lit_sb.write_char('}')
        } else {
          let err_byte = self.current_byte()
          let _ = self.advance()
          return Err(
            SyntaxError::new(
              UnterminatedInterpolation,
              "unmatched `}` in interpolated string; use `}}` for a literal brace",
              Span::new(err_byte, self.current_byte()),
            ),
          )
        }
      Some('\\') => {
        let esc_byte = self.current_byte()
        let _ = self.advance()
        match self.read_escape(esc_byte) {
          Ok(ch) => lit_sb.write_char(ch)
          Err(e) => return Err(e)
        }
      }
      Some(ch) => {
        let _ = self.advance()
        lit_sb.write_char(ch)
      }
      None => break
    }
  }
  Err(
    SyntaxError::new(
      UnterminatedString,
      "unterminated interpolated string literal",
      Span::new(start_byte, self.current_byte()),
    ),
  )
}

///|
fn Lexer::lex_number(
  self : Lexer,
  start_byte : Int32,
) -> Result[TokenKind, SyntaxError] {
  let num_start = self.idx
  // Check radix prefixes: 0x, 0b, 0o
  if self.peek(0) == Some('0') {
    match self.peek(1) {
      Some('x') | Some('X') => {
        let _ = self.advance()
        let _ = self.advance()
        let mut digits = 0
        while !self.eof() {
          match self.peek(0) {
            Some(c) if is_hex_digit(c) => {
              digits += 1
              let _ = self.advance()
            }
            Some('_') => {
              let _ = self.advance()
            }
            _ => break
          }
        }
        if digits == 0 {
          return Err(
            SyntaxError::new(
              InvalidNumber,
              "expected hexadecimal digits after `0x`",
              Span::new(start_byte, self.current_byte()),
            ),
          )
        }
        return Ok(Int(self.slice_chars(num_start, self.idx)))
      }
      Some('b') | Some('B') => {
        let _ = self.advance()
        let _ = self.advance()
        let mut digits = 0
        while !self.eof() {
          match self.peek(0) {
            Some('0') | Some('1') => {
              digits += 1
              let _ = self.advance()
            }
            Some('_') => {
              let _ = self.advance()
            }
            _ => break
          }
        }
        if digits == 0 {
          return Err(
            SyntaxError::new(
              InvalidNumber,
              "expected binary digits after `0b`",
              Span::new(start_byte, self.current_byte()),
            ),
          )
        }
        return Ok(Int(self.slice_chars(num_start, self.idx)))
      }
      Some('o') | Some('O') => {
        let _ = self.advance()
        let _ = self.advance()
        let mut digits = 0
        while !self.eof() {
          match self.peek(0) {
            Some(c) if c >= '0' && c <= '7' => {
              digits += 1
              let _ = self.advance()
            }
            Some('_') => {
              let _ = self.advance()
            }
            _ => break
          }
        }
        if digits == 0 {
          return Err(
            SyntaxError::new(
              InvalidNumber,
              "expected octal digits after `0o`",
              Span::new(start_byte, self.current_byte()),
            ),
          )
        }
        return Ok(Int(self.slice_chars(num_start, self.idx)))
      }
      _ => ()
    }
  }
  while !self.eof() {
    match self.peek(0) {
      Some(c) if is_ascii_digit(c) || c == '_' => {
        let _ = self.advance()
      }
      _ => break
    }
  }
  let mut is_float = false
  // Decimal point only when followed by a digit (never consume `..` range operator).
  if self.peek(0) == Some('.') {
    match self.peek(1) {
      Some(c) if is_ascii_digit(c) => {
        is_float = true
        let _ = self.advance()
        while !self.eof() {
          match self.peek(0) {
            Some(d) if is_ascii_digit(d) || d == '_' => {
              let _ = self.advance()
            }
            _ => break
          }
        }
      }
      _ => ()
    }
  }
  // Scientific notation exponent (e.g. 1e6, 2.5e-3)
  let mut has_exp = false
  match self.peek(0) {
    Some('e') | Some('E') => {
      let mut look = 1
      match self.peek(1) {
        Some('+') | Some('-') => look = 2
        _ => ()
      }
      match self.peek(look) {
        Some(d) if is_ascii_digit(d) => {
          is_float = true
          has_exp = true
          let _ = self.advance()
          if look == 2 {
            let _ = self.advance()
          }
          while !self.eof() {
            match self.peek(0) {
              Some(c) if is_ascii_digit(c) || c == '_' => {
                let _ = self.advance()
              }
              _ => break
            }
          }
        }
        _ => ()
      }
    }
    _ => ()
  }
  let raw_num = self.slice_chars(num_start, self.idx)
  // Check for interval unit suffix like `3days`, `2hours`, `6months`, `1years`.
  if !is_float && !has_exp {
    match self.peek(0) {
      Some(c) if is_ascii_alpha(c) => {
        let unit_start = self.idx
        while !self.eof() {
          match self.peek(0) {
            Some(u) if is_ascii_alpha(u) || u == '_' => {
              let _ = self.advance()
            }
            _ => break
          }
        }
        let unit = self.slice_chars(unit_start, self.idx)
        if is_interval_unit(unit) {
          return Ok(IntervalLit(raw_num, unit))
        }
        return Err(
          SyntaxError::new(
            InvalidNumber,
            "unknown numeric suffix or interval unit `\{unit}`",
            Span::new(start_byte, self.current_byte()),
            hint="valid interval units include years, quarters, months, weeks, days, hours, minutes, seconds, milliseconds, microseconds",
          ),
        )
      }
      _ => ()
    }
  } else {
    match self.peek(0) {
      Some(c) if is_ascii_alpha(c) =>
        return Err(
          SyntaxError::new(
            InvalidNumber,
            "unexpected trailing identifier character `\{c}` after float literal",
            Span::new(start_byte, self.current_byte()),
          ),
        )
      _ => ()
    }
  }
  if is_float {
    Ok(Float(raw_num))
  } else {
    Ok(Int(raw_num))
  }
}

///|
fn is_datetime_body_char(ch : Char) -> Bool {
  is_ascii_digit(ch) ||
  ch == '-' ||
  ch == ':' ||
  ch == 'T' ||
  ch == 't' ||
  ch == 'Z' ||
  ch == 'z' ||
  ch == '+' ||
  ch == '.'
}

///|
fn parse_ascii_2digits(c0 : Char, c1 : Char) -> Int32? {
  if !is_ascii_digit(c0) || !is_ascii_digit(c1) {
    return None
  }
  let d0 = c0.to_int() - '0'.to_int()
  let d1 = c1.to_int() - '0'.to_int()
  Some(d0 * 10 + d1)
}

///|
fn parse_ascii_4digits(c0 : Char, c1 : Char, c2 : Char, c3 : Char) -> Int32? {
  match (parse_ascii_2digits(c0, c1), parse_ascii_2digits(c2, c3)) {
    (Some(hi), Some(lo)) => Some(hi * 100 + lo)
    _ => None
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
fn is_valid_date_part(s : String) -> Bool {
  let chars : Array[Char] = []
  for ch in s {
    chars.push(ch)
  }
  if chars.length() != 10 || chars[4] != '-' || chars[7] != '-' {
    return false
  }
  match
    (
      parse_ascii_4digits(chars[0], chars[1], chars[2], chars[3]),
      parse_ascii_2digits(chars[5], chars[6]),
      parse_ascii_2digits(chars[8], chars[9]),
    ) {
    (Some(year), Some(month), Some(day)) =>
      year >= 0 &&
      year <= 9999 &&
      month >= 1 &&
      month <= 12 &&
      day >= 1 &&
      day <= gregorian_days_in_month(year, month)
    _ => false
  }
}

///|
fn is_valid_time_part(s : String) -> Bool {
  let chars : Array[Char] = []
  for ch in s {
    chars.push(ch)
  }
  let n = chars.length()
  if n < 5 || chars[2] != ':' {
    return false
  }
  match
    (
      parse_ascii_2digits(chars[0], chars[1]),
      parse_ascii_2digits(chars[3], chars[4]),
    ) {
    (Some(hour), Some(minute)) if hour >= 0 &&
      hour <= 23 &&
      minute >= 0 &&
      minute <= 59 => ()
    _ => return false
  }
  let mut i = 5
  let mut has_seconds = false
  if i < n && chars[i] == ':' {
    if i + 2 >= n {
      return false
    }
    match parse_ascii_2digits(chars[i + 1], chars[i + 2]) {
      Some(sec) if sec >= 0 && sec <= 59 => ()
      _ => return false
    }
    has_seconds = true
    i += 3
  }
  if i < n && chars[i] == '.' {
    // Fractional seconds require an explicit `:SS` component (reject `@12:30.5`).
    if !has_seconds {
      return false
    }
    i += 1
    let frac_start = i
    while i < n && is_ascii_digit(chars[i]) {
      i += 1
    }
    if i == frac_start {
      return false
    }
  }
  if i == n {
    return true
  }
  if chars[i] == 'Z' || chars[i] == 'z' {
    return i + 1 == n
  }
  if chars[i] == '+' || chars[i] == '-' {
    let rem = n - (i + 1)
    if rem == 4 {
      match
        (
          parse_ascii_2digits(chars[i + 1], chars[i + 2]),
          parse_ascii_2digits(chars[i + 3], chars[i + 4]),
        ) {
        (Some(oh), Some(om)) => oh >= 0 && oh <= 23 && om >= 0 && om <= 59
        _ => false
      }
    } else if rem == 5 && chars[i + 3] == ':' {
      match
        (
          parse_ascii_2digits(chars[i + 1], chars[i + 2]),
          parse_ascii_2digits(chars[i + 4], chars[i + 5]),
        ) {
        (Some(oh), Some(om)) => oh >= 0 && oh <= 23 && om >= 0 && om <= 59
        _ => false
      }
    } else {
      false
    }
  } else {
    false
  }
}

///|
fn Lexer::lex_datetime(
  self : Lexer,
  start_byte : Int32,
) -> Result[TokenKind, SyntaxError] {
  let _ = self.advance() // consume '@'
  let body_start = self.idx
  while !self.eof() {
    match self.peek(0) {
      Some('.') if self.peek(1) == Some('.') => break // stop before `..` range!
      Some(c) if is_datetime_body_char(c) => {
        let _ = self.advance()
      }
      _ => break
    }
  }
  let body = self.slice_chars(body_start, self.idx)
  let chars : Array[Char] = []
  for ch in body {
    chars.push(ch)
  }
  let mut t_idx = -1
  for i in 0..<chars.length() {
    if chars[i] == 'T' || chars[i] == 't' {
      t_idx = i
      break
    }
  }
  if t_idx >= 0 {
    let d_sb = StringBuilder()
    for i in 0..<t_idx {
      d_sb.write_char(chars[i])
    }
    let t_sb = StringBuilder()
    for i in (t_idx + 1)..<chars.length() {
      t_sb.write_char(chars[i])
    }
    if is_valid_date_part(d_sb.to_string()) &&
      is_valid_time_part(t_sb.to_string()) {
      return Ok(TimestampLit(body))
    }
    return Err(
      SyntaxError::new(
        InvalidDateTime,
        "invalid timestamp literal `@\{body}`",
        Span::new(start_byte, self.current_byte()),
        hint="expected ISO-8601 format like `@2026-12-01T08:30:00Z`",
      ),
    )
  }
  if is_valid_date_part(body) {
    return Ok(DateLit(body))
  }
  if is_valid_time_part(body) {
    return Ok(TimeLit(body))
  }
  Err(
    SyntaxError::new(
      InvalidDateTime,
      "invalid date or time literal `@\{body}`",
      Span::new(start_byte, self.current_byte()),
      hint="expected `@YYYY-MM-DD`, `@HH:MM:SS`, or `@YYYY-MM-DDTHH:MM:SSZ`",
    ),
  )
}

///|
fn Lexer::lex_all(self : Lexer) -> Result[LexResult, SyntaxError] {
  let mut saw_space = true
  while !self.eof() {
    let ch = self.peek(0).unwrap()
    if is_horizontal_space(ch) {
      saw_space = true
      let _ = self.advance()
      continue
    }
    // Line continuation backslash followed by newline (`\<newline>`)
    if ch == '\\' {
      if self.peek(1) == Some('\n') {
        let _ = self.advance()
        let _ = self.advance()
        saw_space = true
        continue
      }
      if self.peek(1) == Some('\r') && self.peek(2) == Some('\n') {
        let _ = self.advance()
        let _ = self.advance()
        let _ = self.advance()
        saw_space = true
        continue
      }
      // PRQL line-wrap backslash at start of continuation line: consume it and drop preceding Newline.
      if !self.has_token_on_line {
        match self.tokens.last() {
          Some(last_tok) if last_tok.kind == Newline => {
            let _ = self.tokens.pop()
            self.has_token_on_line = true
          }
          _ => ()
        }
        let _ = self.advance()
        saw_space = true
        continue
      }
    }
    // Comments `#` and doc comments `#!`
    if ch == '#' {
      let start_byte = self.current_byte()
      let comment_line = self.line
      let is_inline = self.has_token_on_line
      let _ = self.advance()
      let kind = if self.peek(0) == Some('!') {
        let _ = self.advance()
        CommentKind::Doc
      } else {
        CommentKind::Line
      }
      let text_start = self.idx
      while !self.eof() {
        match self.peek(0) {
          Some('\n') | Some('\r') => break
          _ => {
            let _ = self.advance()
          }
        }
      }
      let text = self.slice_chars(text_start, self.idx)
      self.comments.push({
        kind,
        text,
        span: Span::new(start_byte, self.current_byte()),
        line: comment_line,
        is_inline,
      })
      continue
    }
    // Newlines (\n or \r\n or \r)
    if ch == '\n' || ch == '\r' {
      let start_byte = self.current_byte()
      let tok_line = self.line
      if ch == '\r' {
        let _ = self.advance()
        if self.peek(0) == Some('\n') {
          let _ = self.advance()
        } else {
          self.line += 1
        }
      } else {
        let _ = self.advance()
      }
      match
        self.push_token(
          Newline,
          start_byte,
          self.current_byte(),
          tok_line,
          true,
        ) {
        Ok(_) => ()
        Err(e) => return Err(e)
      }
      saw_space = true
      continue
    }
    let start_byte = self.current_byte()
    let tok_line = self.line
    let space_before = saw_space
    saw_space = false
    // Prefixed strings: r"...", f"...", s"..." (single, double, or multi-quote)
    if (ch == 'r' || ch == 'f' || ch == 's') &&
      (self.peek(1) == Some('"') || self.peek(1) == Some('\'')) {
      let _ = self.advance()
      let quote = self.peek(0).unwrap()
      let kind_res = if ch == 'r' {
        match self.lex_plain_or_raw_string(start_byte, quote, true) {
          Ok(s) => Ok(TokenKind::RawStringLit(s))
          Err(e) => Err(e)
        }
      } else if ch == 'f' {
        match self.lex_interpolated_string(start_byte, quote, 0) {
          Ok(parts) => Ok(TokenKind::FStringLit(parts))
          Err(e) => Err(e)
        }
      } else {
        match self.lex_interpolated_string(start_byte, quote, 0) {
          Ok(parts) => Ok(TokenKind::SStringLit(parts))
          Err(e) => Err(e)
        }
      }
      match kind_res {
        Ok(kind) =>
          match
            self.push_token(
              kind,
              start_byte,
              self.current_byte(),
              tok_line,
              space_before,
            ) {
            Ok(_) => continue
            Err(e) => return Err(e)
          }
        Err(e) => return Err(e)
      }
    }
    // Plain strings: "...", '...', """...""", '''...'''
    if ch == '"' || ch == '\'' {
      match self.lex_plain_or_raw_string(start_byte, ch, false) {
        Ok(s) =>
          match
            self.push_token(
              StringLit(s),
              start_byte,
              self.current_byte(),
              tok_line,
              space_before,
            ) {
            Ok(_) => continue
            Err(e) => return Err(e)
          }
        Err(e) => return Err(e)
      }
    }
    // Backtick-quoted identifier: `...`
    if ch == '`' {
      let _ = self.advance()
      let content_start = self.idx
      while !self.eof() && self.peek(0) != Some('`') {
        let _ = self.advance()
      }
      if self.peek(0) != Some('`') {
        return Err(
          SyntaxError::new(
            UnterminatedBacktickIdent,
            "unterminated backtick-quoted identifier",
            Span::new(start_byte, self.current_byte()),
          ),
        )
      }
      let ident_text = self.slice_chars(content_start, self.idx)
      let _ = self.advance()
      if ident_text.is_empty() {
        return Err(
          SyntaxError::new(
            InvalidCharacter,
            "empty backtick-quoted identifier `` `` is not allowed",
            Span::new(start_byte, self.current_byte()),
          ),
        )
      }
      match
        self.push_token(
          QuotedIdent(ident_text),
          start_byte,
          self.current_byte(),
          tok_line,
          space_before,
        ) {
        Ok(_) => continue
        Err(e) => return Err(e)
      }
    }
    // Annotation `@{` or Date/Time/Timestamp `@2026-12-01`
    if ch == '@' {
      if self.peek(1) == Some('{') {
        let _ = self.advance()
        let _ = self.advance()
        match
          self.push_token(
            AnnotateStart,
            start_byte,
            self.current_byte(),
            tok_line,
            space_before,
          ) {
          Ok(_) => continue
          Err(e) => return Err(e)
        }
      }
      match self.lex_datetime(start_byte) {
        Ok(kind) =>
          match
            self.push_token(
              kind,
              start_byte,
              self.current_byte(),
              tok_line,
              space_before,
            ) {
            Ok(_) => continue
            Err(e) => return Err(e)
          }
        Err(e) => return Err(e)
      }
    }
    // Bind parameter `$1` or `$name`
    if ch == '$' {
      let _ = self.advance()
      let p_start = self.idx
      while !self.eof() {
        match self.peek(0) {
          Some(c) if is_ident_continue(c) => {
            let _ = self.advance()
          }
          _ => break
        }
      }
      let p_name = self.slice_chars(p_start, self.idx)
      if p_name.is_empty() {
        return Err(
          SyntaxError::new(
            InvalidCharacter,
            "expected parameter name or number after `$`",
            Span::new(start_byte, self.current_byte()),
          ),
        )
      }
      match
        self.push_token(
          Param(p_name),
          start_byte,
          self.current_byte(),
          tok_line,
          space_before,
        ) {
        Ok(_) => continue
        Err(e) => return Err(e)
      }
    }
    // Numbers & Intervals
    if is_ascii_digit(ch) {
      match self.lex_number(start_byte) {
        Ok(kind) =>
          match
            self.push_token(
              kind,
              start_byte,
              self.current_byte(),
              tok_line,
              space_before,
            ) {
            Ok(_) => continue
            Err(e) => return Err(e)
          }
        Err(e) => return Err(e)
      }
    }
    // Identifiers & Keywords
    if is_ident_start(ch) {
      let id_start = self.idx
      while !self.eof() {
        match self.peek(0) {
          Some(c) if is_ident_continue(c) => {
            let _ = self.advance()
          }
          _ => break
        }
      }
      let word = self.slice_chars(id_start, self.idx)
      let kind = match word {
        "true" => TokenKind::True
        "false" => TokenKind::False
        "null" => TokenKind::Null
        "let" => TokenKind::Let
        "type" => TokenKind::Type
        "import" => TokenKind::Import
        _ => TokenKind::Ident(word)
      }
      match
        self.push_token(
          kind,
          start_byte,
          self.current_byte(),
          tok_line,
          space_before,
        ) {
        Ok(_) => continue
        Err(e) => return Err(e)
      }
    }
    // Two-character and single-character operators & punctuation
    let kind : TokenKind = match ch {
      '(' => {
        let _ = self.advance()
        LParen
      }
      ')' => {
        let _ = self.advance()
        RParen
      }
      '{' => {
        let _ = self.advance()
        LBrace
      }
      '}' => {
        let _ = self.advance()
        RBrace
      }
      '[' => {
        let _ = self.advance()
        LBracket
      }
      ']' => {
        let _ = self.advance()
        RBracket
      }
      ',' => {
        let _ = self.advance()
        Comma
      }
      ':' => {
        let _ = self.advance()
        Colon
      }
      '+' => {
        let _ = self.advance()
        Plus
      }
      '%' => {
        let _ = self.advance()
        Percent
      }
      '.' => {
        let _ = self.advance()
        if self.peek(0) == Some('.') {
          let _ = self.advance()
          Range
        } else {
          Dot
        }
      }
      '-' => {
        let _ = self.advance()
        if self.peek(0) == Some('>') {
          let _ = self.advance()
          Arrow
        } else {
          Minus
        }
      }
      '*' => {
        let _ = self.advance()
        if self.peek(0) == Some('*') {
          let _ = self.advance()
          Pow
        } else {
          Star
        }
      }
      '/' => {
        let _ = self.advance()
        if self.peek(0) == Some('/') {
          let _ = self.advance()
          DoubleSlash
        } else {
          Slash
        }
      }
      '=' => {
        let _ = self.advance()
        if self.peek(0) == Some('=') {
          let _ = self.advance()
          Eq
        } else if self.peek(0) == Some('>') {
          let _ = self.advance()
          FatArrow
        } else {
          Assign
        }
      }
      '!' => {
        let _ = self.advance()
        if self.peek(0) == Some('=') {
          let _ = self.advance()
          Ne
        } else {
          Bang
        }
      }
      '~' =>
        if self.peek(1) == Some('=') {
          let _ = self.advance()
          let _ = self.advance()
          RegexSearch
        } else {
          let _ = self.advance()
          return Err(
            SyntaxError::new(
              InvalidCharacter,
              "unexpected `~`; did you mean regex match `~=`?",
              Span::new(start_byte, self.current_byte()),
            ),
          )
        }
      '<' => {
        let _ = self.advance()
        if self.peek(0) == Some('=') {
          let _ = self.advance()
          Lte
        } else {
          Lt
        }
      }
      '>' => {
        let _ = self.advance()
        if self.peek(0) == Some('=') {
          let _ = self.advance()
          Gte
        } else {
          Gt
        }
      }
      '&' =>
        if self.peek(1) == Some('&') {
          let _ = self.advance()
          let _ = self.advance()
          And
        } else {
          let _ = self.advance()
          return Err(
            SyntaxError::new(
              InvalidCharacter,
              "unexpected `&`; use `&&` for logical AND",
              Span::new(start_byte, self.current_byte()),
            ),
          )
        }
      '|' => {
        let _ = self.advance()
        if self.peek(0) == Some('|') {
          let _ = self.advance()
          Or
        } else {
          Pipe
        }
      }
      '?' =>
        if self.peek(1) == Some('?') {
          let _ = self.advance()
          let _ = self.advance()
          Coalesce
        } else {
          let _ = self.advance()
          return Err(
            SyntaxError::new(
              InvalidCharacter,
              "unexpected `?`; use `??` for null coalescing",
              Span::new(start_byte, self.current_byte()),
            ),
          )
        }
      _ => {
        let _ = self.advance()
        return Err(
          SyntaxError::new(
            InvalidCharacter,
            "unexpected character `\{ch}`",
            Span::new(start_byte, self.current_byte()),
          ),
        )
      }
    }
    match
      self.push_token(
        kind,
        start_byte,
        self.current_byte(),
        tok_line,
        space_before,
      ) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
  }
  let end_byte = self.current_byte()
  self.tokens.push({
    kind: Eof,
    span: Span::new(end_byte, end_byte),
    line: self.line,
    space_before: true,
    space_after: true,
  })
  Ok({ tokens: self.tokens, comments: self.comments, })
}

///|
/// Lex PRQL source code into tokens and preserved comments with default limits.
pub fn lex(source : String) -> Result[LexResult, SyntaxError] {
  lex_with_limits(source, ParseLimits::default())
}

///|
/// Lex PRQL source code with explicit resource guardrails.
pub fn lex_with_limits(
  source : String,
  limits : ParseLimits,
) -> Result[LexResult, SyntaxError] {
  lex_at_offset(source, limits, 0)
}

///|
fn lex_at_offset_with_budget(
  source : String,
  limits : ParseLimits,
  base_offset : Int32,
  initial_tokens : Int32,
) -> Result[(LexResult, Int32), SyntaxError] {
  match Lexer::from_source(source, limits, base_offset, initial_tokens~) {
    Ok(lexer) =>
      match lexer.lex_all() {
        Ok(res) => Ok((res, lexer.token_budget_used))
        Err(e) => Err(e)
      }
    Err(e) => Err(e)
  }
}

///|
fn lex_at_offset(
  source : String,
  limits : ParseLimits,
  base_offset : Int32,
) -> Result[LexResult, SyntaxError] {
  match lex_at_offset_with_budget(source, limits, base_offset, 0) {
    Ok((res, _)) => Ok(res)
    Err(e) => Err(e)
  }
}
