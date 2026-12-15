///|
/// Hard safety ceilings for browser-configurable `CompileLimits` overrides.
const STUDIO_HARD_MAX_SOURCE_BYTES : Int32 = 2097152

///|
const STUDIO_HARD_MAX_TOKENS : Int32 = 1000000

///|
const STUDIO_HARD_MAX_AST_NODES : Int32 = 1000000

///|
const STUDIO_HARD_MAX_PARSE_DEPTH : Int32 = 512

///|
const STUDIO_HARD_MAX_CALL_DEPTH : Int32 = 256

///|
const STUDIO_HARD_MAX_EXPANSION_STEPS : Int32 = 100000

///|
const STUDIO_HARD_MAX_CTE_COUNT : Int32 = 256

///|
const STUDIO_HARD_MAX_OUTPUT_BYTES : Int32 = 16777216

///|
const MAX_OPTIONS_JSON_BYTES : Int32 = 65536

///|
priv enum StudioStopAfter {
  StopParse
  StopResolve
  StopLineage
  StopSql
}

///|
priv struct StudioV2Options {
  target : @sql.Dialect?
  compact : Bool
  signature_comment : Bool
  detailed_lineage : Bool
  redact_credentials : Bool
  stop_after : StudioStopAfter
  limits : @rq.CompileLimits
  semantic_policy : @semantic.SemanticPolicy
  sql_policy : @sql.SqlPolicy
}

///|
priv enum OptionsScope {
  ScopeAnalyze
  ScopeCompare
  ScopeFormat
}

///|
priv enum JsonVal {
  JNull
  JBool(Bool)
  JInt(Int64)
  JNonIntNumber
  JStr(String)
  JObj(Array[(String, JsonVal)])
  JArr
}

///|
priv struct JsonParser {
  chars : Array[Char]
  mut pos : Int32
  len : Int32
}

///|
fn JsonParser::new(src : String) -> JsonParser {
  let chars : Array[Char] = []
  for ch in src {
    chars.push(ch)
  }
  { chars, pos: 0, len: chars.length(), }
}

///|
fn JsonParser::skip_ws(self : JsonParser) -> Unit {
  while self.pos < self.len {
    match self.chars[self.pos] {
      ' ' | '\t' | '\n' | '\r' => self.pos += 1
      _ => break
    }
  }
}

///|
fn hex_val(ch : Char) -> Int32? {
  let c = ch.to_int()
  if c >= 48 && c <= 57 {
    Some(c - 48)
  } else if c >= 65 && c <= 70 {
    Some(c - 55)
  } else if c >= 97 && c <= 102 {
    Some(c - 87)
  } else {
    None
  }
}

///|
fn JsonParser::parse_hex4(self : JsonParser) -> Result[Int32, OptionError] {
  if self.pos + 4 > self.len {
    return Err({
      code: "invalid_options",
      message: "truncated \\uXXXX escape in options JSON",
      hint: None,
    })
  }
  let mut acc : Int32 = 0
  for _ in 0..<4 {
    match hex_val(self.chars[self.pos]) {
      Some(d) => {
        acc = (acc << 4) | d
        self.pos += 1
      }
      None =>
        return Err({
          code: "invalid_options",
          message: "invalid hex digit in \\uXXXX escape in options JSON",
          hint: None,
        })
    }
  }
  Ok(acc)
}

///|
fn JsonParser::parse_string(self : JsonParser) -> Result[String, OptionError] {
  if self.pos >= self.len || self.chars[self.pos] != '"' {
    return Err({
      code: "invalid_options",
      message: "expected string in options JSON",
      hint: None,
    })
  }
  self.pos += 1
  let sb = StringBuilder()
  while self.pos < self.len {
    let ch = self.chars[self.pos]
    self.pos += 1
    if ch == '"' {
      return Ok(sb.to_string())
    }
    if ch.to_int() < 0x20 {
      return Err({
        code: "invalid_options",
        message: "unescaped control character in options JSON string",
        hint: None,
      })
    }
    if ch == '\\' {
      if self.pos >= self.len {
        return Err({
          code: "invalid_options",
          message: "unterminated escape in options JSON string",
          hint: None,
        })
      }
      let esc = self.chars[self.pos]
      self.pos += 1
      match esc {
        '"' => sb.write_char('"')
        '\\' => sb.write_char('\\')
        '/' => sb.write_char('/')
        'b' => sb.write_char('\b')
        'f' => sb.write_char('\u{000C}')
        'n' => sb.write_char('\n')
        'r' => sb.write_char('\r')
        't' => sb.write_char('\t')
        'u' =>
          match self.parse_hex4() {
            Err(e) => return Err(e)
            Ok(code) =>
              if code >= 0xD800 && code <= 0xDBFF {
                if self.pos + 2 <= self.len &&
                  self.chars[self.pos] == '\\' &&
                  self.chars[self.pos + 1] == 'u' {
                  self.pos += 2
                  match self.parse_hex4() {
                    Err(e) => return Err(e)
                    Ok(low) =>
                      if low >= 0xDC00 && low <= 0xDFFF {
                        let cp = 0x10000 +
                          ((code - 0xD800) << 10) +
                          (low - 0xDC00)
                        sb.write_char(cp.unsafe_to_char())
                      } else {
                        return Err({
                          code: "invalid_options",
                          message: "invalid surrogate pair in options JSON",
                          hint: None,
                        })
                      }
                  }
                } else {
                  return Err({
                    code: "invalid_options",
                    message: "unpaired high surrogate in options JSON",
                    hint: None,
                  })
                }
              } else if code >= 0xDC00 && code <= 0xDFFF {
                return Err({
                  code: "invalid_options",
                  message: "unexpected low surrogate in options JSON",
                  hint: None,
                })
              } else {
                sb.write_char(code.unsafe_to_char())
              }
          }
        _ =>
          return Err({
            code: "invalid_options",
            message: "invalid escape sequence in options JSON",
            hint: None,
          })
      }
    } else {
      sb.write_char(ch)
    }
  }
  Err({
    code: "invalid_options",
    message: "unterminated string in options JSON",
    hint: None,
  })
}

///|
fn JsonParser::parse_number(self : JsonParser) -> Result[JsonVal, OptionError] {
  let start = self.pos
  let mut neg = false
  if self.pos < self.len && self.chars[self.pos] == '-' {
    neg = true
    self.pos += 1
  }
  if self.pos >= self.len {
    return Err({
      code: "invalid_options",
      message: "invalid number in options JSON",
      hint: None,
    })
  }
  let mut acc : Int64 = 0L
  let mut overflow = false
  if self.chars[self.pos] == '0' {
    self.pos += 1
    if self.pos < self.len &&
      self.chars[self.pos] >= '0' &&
      self.chars[self.pos] <= '9' {
      return Err({
        code: "invalid_options",
        message: "leading zero in options JSON number",
        hint: None,
      })
    }
  } else if self.chars[self.pos] >= '1' && self.chars[self.pos] <= '9' {
    while self.pos < self.len &&
          self.chars[self.pos] >= '0' &&
          self.chars[self.pos] <= '9' {
      let d = (self.chars[self.pos].to_int() - 48).to_int64()
      if acc > 900000000000000000L {
        overflow = true
      } else {
        acc = acc * 10L + d
      }
      self.pos += 1
    }
  } else {
    return Err({
      code: "invalid_options",
      message: "invalid number in options JSON",
      hint: None,
    })
  }
  let mut is_float = false
  if self.pos < self.len && self.chars[self.pos] == '.' {
    is_float = true
    self.pos += 1
    let frac_start = self.pos
    while self.pos < self.len &&
          self.chars[self.pos] >= '0' &&
          self.chars[self.pos] <= '9' {
      self.pos += 1
    }
    if self.pos == frac_start {
      return Err({
        code: "invalid_options",
        message: "invalid fractional number in options JSON",
        hint: None,
      })
    }
  }
  if self.pos < self.len &&
    (self.chars[self.pos] == 'e' || self.chars[self.pos] == 'E') {
    is_float = true
    self.pos += 1
    if self.pos < self.len &&
      (self.chars[self.pos] == '+' || self.chars[self.pos] == '-') {
      self.pos += 1
    }
    let exp_start = self.pos
    while self.pos < self.len &&
          self.chars[self.pos] >= '0' &&
          self.chars[self.pos] <= '9' {
      self.pos += 1
    }
    if self.pos == exp_start {
      return Err({
        code: "invalid_options",
        message: "invalid exponent in options JSON number",
        hint: None,
      })
    }
  }
  if self.pos == start {
    return Err({
      code: "invalid_options",
      message: "invalid number in options JSON",
      hint: None,
    })
  }
  if is_float || overflow {
    Ok(JNonIntNumber)
  } else if neg {
    Ok(JInt(-acc))
  } else {
    Ok(JInt(acc))
  }
}

///|
fn JsonParser::expect_lit(
  self : JsonParser,
  lit : String,
) -> Result[Unit, OptionError] {
  for ch in lit {
    if self.pos >= self.len || self.chars[self.pos] != ch {
      return Err({
        code: "invalid_options",
        message: "unexpected token in options JSON",
        hint: None,
      })
    }
    self.pos += 1
  }
  Ok(())
}

///|
fn JsonParser::parse_value(
  self : JsonParser,
  depth : Int32,
) -> Result[JsonVal, OptionError] {
  if depth > 8 {
    return Err({
      code: "invalid_options",
      message: "options JSON nesting depth exceeded",
      hint: None,
    })
  }
  self.skip_ws()
  if self.pos >= self.len {
    return Err({
      code: "invalid_options",
      message: "unexpected end of options JSON",
      hint: None,
    })
  }
  match self.chars[self.pos] {
    '"' =>
      match self.parse_string() {
        Ok(s) => Ok(JStr(s))
        Err(e) => Err(e)
      }
    't' =>
      match self.expect_lit("true") {
        Ok(_) => Ok(JBool(true))
        Err(e) => Err(e)
      }
    'f' =>
      match self.expect_lit("false") {
        Ok(_) => Ok(JBool(false))
        Err(e) => Err(e)
      }
    'n' =>
      match self.expect_lit("null") {
        Ok(_) => Ok(JNull)
        Err(e) => Err(e)
      }
    '[' => {
      self.pos += 1
      self.skip_ws()
      if self.pos < self.len && self.chars[self.pos] == ']' {
        self.pos += 1
        return Ok(JArr)
      }
      while true {
        match self.parse_value(depth + 1) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
        self.skip_ws()
        if self.pos < self.len && self.chars[self.pos] == ',' {
          self.pos += 1
        } else if self.pos < self.len && self.chars[self.pos] == ']' {
          self.pos += 1
          return Ok(JArr)
        } else {
          return Err({
            code: "invalid_options",
            message: "expected ',' or ']' in options JSON array",
            hint: None,
          })
        }
      }
      Ok(JArr)
    }
    '{' => {
      self.pos += 1
      self.skip_ws()
      let pairs : Array[(String, JsonVal)] = []
      let seen : Map[String, Bool] = Map([])
      if self.pos < self.len && self.chars[self.pos] == '}' {
        self.pos += 1
        return Ok(JObj(pairs))
      }
      while true {
        self.skip_ws()
        let key = match self.parse_string() {
          Ok(k) => k
          Err(e) => return Err(e)
        }
        if seen.contains(key) {
          return Err({
            code: "invalid_options",
            message: "duplicate key `\{key}` in options JSON",
            hint: None,
          })
        }
        seen.set(key, true)
        self.skip_ws()
        if self.pos >= self.len || self.chars[self.pos] != ':' {
          return Err({
            code: "invalid_options",
            message: "expected ':' after key `\{key}` in options JSON",
            hint: None,
          })
        }
        self.pos += 1
        let val = match self.parse_value(depth + 1) {
          Ok(v) => v
          Err(e) => return Err(e)
        }
        pairs.push((key, val))
        self.skip_ws()
        if self.pos < self.len && self.chars[self.pos] == ',' {
          self.pos += 1
        } else if self.pos < self.len && self.chars[self.pos] == '}' {
          self.pos += 1
          return Ok(JObj(pairs))
        } else {
          return Err({
            code: "invalid_options",
            message: "expected ',' or '}' in options JSON object",
            hint: None,
          })
        }
      }
      Ok(JObj(pairs))
    }
    _ => self.parse_number()
  }
}

///|
fn parse_json_root_object(
  raw : String,
) -> Result[Array[(String, JsonVal)], OptionError] {
  if raw.length() > MAX_OPTIONS_JSON_BYTES {
    return Err({
      code: "invalid_options",
      message: "options JSON exceeds maximum size of \{MAX_OPTIONS_JSON_BYTES} bytes",
      hint: None,
    })
  }
  let p = JsonParser::new(raw)
  p.skip_ws()
  if p.pos >= p.len {
    return Ok([])
  }
  let val = match p.parse_value(0) {
    Ok(v) => v
    Err(e) => return Err(e)
  }
  p.skip_ws()
  if p.pos != p.len {
    return Err({
      code: "invalid_options",
      message: "trailing characters after options JSON",
      hint: None,
    })
  }
  match val {
    JObj(pairs) => Ok(pairs)
    JArr | JNull | JBool(_) | JInt(_) | JNonIntNumber | JStr(_) =>
      Err({
        code: "invalid_options",
        message: "options JSON must be an object",
        hint: Some("pass a JSON object string such as `{}`"),
      })
  }
}

///|
fn expect_bool_field(key : String, val : JsonVal) -> Result[Bool, OptionError] {
  match val {
    JBool(b) => Ok(b)
    _ =>
      Err({
        code: "invalid_options",
        message: "option `\{key}` must be a boolean",
        hint: None,
      })
  }
}

///|
fn expect_limit_int(
  key : String,
  val : JsonVal,
  default_val : Int32,
  ceiling : Int32,
) -> Result[Int32, OptionError] {
  match val {
    JNull => Ok(default_val)
    JInt(v) =>
      if v == 0L {
        Ok(default_val)
      } else if v < 0L || v > ceiling.to_int64() {
        Err({
          code: "invalid_limit",
          message: "\{key} must be 0 (default) or in 1..\{ceiling}, got \{v}",
          hint: Some(
            "pass 0 for the default limit or a positive integer within the safe ceiling",
          ),
        })
      } else {
        Ok(v.to_int())
      }
    _ =>
      Err({
        code: "invalid_limit",
        message: "\{key} must be an integer (0 for default, or 1..\{ceiling})",
        hint: Some(
          "pass 0 for the default limit or a positive integer within the safe ceiling",
        ),
      })
  }
}

///|
fn parse_limits_object(val : JsonVal) -> Result[@rq.CompileLimits, OptionError] {
  let def = @rq.CompileLimits::default()
  let pairs = match val {
    JNull => return Ok(def)
    JObj(ps) => ps
    _ =>
      return Err({
        code: "invalid_options",
        message: "option `limits` must be an object",
        hint: None,
      })
  }
  let mut max_source_bytes = def.parse.max_source_bytes
  let mut max_tokens = def.parse.max_tokens
  let mut max_ast_nodes = def.parse.max_ast_nodes
  let mut max_parse_depth = def.parse.max_parse_depth
  let mut max_call_depth = def.max_call_depth
  let mut max_expansion_steps = def.max_expansion_steps
  let mut max_cte_count = def.max_cte_count
  let mut max_output_bytes = def.max_output_bytes
  for pair in pairs {
    let (k, v) = pair
    match k {
      "max_source_bytes" =>
        match
          expect_limit_int(
            k,
            v,
            def.parse.max_source_bytes,
            STUDIO_HARD_MAX_SOURCE_BYTES,
          ) {
          Ok(n) => max_source_bytes = n
          Err(e) => return Err(e)
        }
      "max_tokens" =>
        match
          expect_limit_int(k, v, def.parse.max_tokens, STUDIO_HARD_MAX_TOKENS) {
          Ok(n) => max_tokens = n
          Err(e) => return Err(e)
        }
      "max_ast_nodes" =>
        match
          expect_limit_int(
            k,
            v,
            def.parse.max_ast_nodes,
            STUDIO_HARD_MAX_AST_NODES,
          ) {
          Ok(n) => max_ast_nodes = n
          Err(e) => return Err(e)
        }
      "max_parse_depth" =>
        match
          expect_limit_int(
            k,
            v,
            def.parse.max_parse_depth,
            STUDIO_HARD_MAX_PARSE_DEPTH,
          ) {
          Ok(n) => max_parse_depth = n
          Err(e) => return Err(e)
        }
      "max_call_depth" =>
        match
          expect_limit_int(k, v, def.max_call_depth, STUDIO_HARD_MAX_CALL_DEPTH) {
          Ok(n) => max_call_depth = n
          Err(e) => return Err(e)
        }
      "max_expansion_steps" =>
        match
          expect_limit_int(
            k,
            v,
            def.max_expansion_steps,
            STUDIO_HARD_MAX_EXPANSION_STEPS,
          ) {
          Ok(n) => max_expansion_steps = n
          Err(e) => return Err(e)
        }
      "max_cte_count" =>
        match
          expect_limit_int(k, v, def.max_cte_count, STUDIO_HARD_MAX_CTE_COUNT) {
          Ok(n) => max_cte_count = n
          Err(e) => return Err(e)
        }
      "max_output_bytes" =>
        match
          expect_limit_int(
            k,
            v,
            def.max_output_bytes,
            STUDIO_HARD_MAX_OUTPUT_BYTES,
          ) {
          Ok(n) => max_output_bytes = n
          Err(e) => return Err(e)
        }
      _ =>
        return Err({
          code: "invalid_options",
          message: "unknown limit key `\{k}`",
          hint: Some(
            "supported limits: max_source_bytes, max_tokens, max_ast_nodes, max_parse_depth, max_call_depth, max_expansion_steps, max_cte_count, max_output_bytes",
          ),
        })
    }
  }
  Ok({
    parse: { max_source_bytes, max_tokens, max_ast_nodes, max_parse_depth, },
    max_call_depth,
    max_expansion_steps,
    max_cte_count,
    max_output_bytes,
  })
}

///|
fn parse_semantic_policy_object(
  val : JsonVal,
) -> Result[@semantic.SemanticPolicy, OptionError] {
  let def = @semantic.SemanticPolicy::default()
  let pairs = match val {
    JNull => return Ok(def)
    JObj(ps) => ps
    _ =>
      return Err({
        code: "invalid_options",
        message: "option `semantic_policy` must be an object",
        hint: None,
      })
  }
  let mut strict_duplicate_aliases = def.strict_duplicate_aliases
  let mut strict_return_types = def.strict_return_types
  let mut first_last_explicit_frames = def.first_last_explicit_frames
  for pair in pairs {
    let (k, v) = pair
    match k {
      "strict_duplicate_aliases" =>
        match expect_bool_field(k, v) {
          Ok(b) => strict_duplicate_aliases = b
          Err(e) => return Err(e)
        }
      "strict_return_types" =>
        match expect_bool_field(k, v) {
          Ok(b) => strict_return_types = b
          Err(e) => return Err(e)
        }
      "first_last_explicit_frames" =>
        match expect_bool_field(k, v) {
          Ok(b) => first_last_explicit_frames = b
          Err(e) => return Err(e)
        }
      _ =>
        return Err({
          code: "invalid_options",
          message: "unknown semantic_policy key `\{k}`",
          hint: Some(
            "supported keys: strict_duplicate_aliases, strict_return_types, first_last_explicit_frames",
          ),
        })
    }
  }
  Ok({
    strict_duplicate_aliases,
    strict_return_types,
    first_last_explicit_frames,
  })
}

///|
fn parse_sql_policy_object(
  val : JsonVal,
) -> Result[@sql.SqlPolicy, OptionError] {
  let def = @sql.SqlPolicy::default()
  let pairs = match val {
    JNull => return Ok(def)
    JObj(ps) => ps
    _ =>
      return Err({
        code: "invalid_options",
        message: "option `sql_policy` must be an object",
        hint: None,
      })
  }
  let mut reject_format_specifiers = def.reject_format_specifiers
  let mut sqlite_profile = def.sqlite_profile
  let mut intersect_mode = def.intersect_mode
  for pair in pairs {
    let (k, v) = pair
    match k {
      "reject_format_specifiers" =>
        match expect_bool_field(k, v) {
          Ok(b) => reject_format_specifiers = b
          Err(e) => return Err(e)
        }
      "sqlite_profile" =>
        match v {
          JStr("minimal") => sqlite_profile = Minimal
          JStr("math") => sqlite_profile = MathExtensions
          JStr("math-regexp") => sqlite_profile = MathAndRegexp
          _ =>
            return Err({
              code: "invalid_options",
              message: "invalid value for `sql_policy.sqlite_profile`",
              hint: Some("expected `minimal`, `math`, or `math-regexp`"),
            })
        }
      "intersect_mode" =>
        match v {
          JStr("upstream") => intersect_mode = Upstream
          JStr("bag-all") => intersect_mode = BagAll
          _ =>
            return Err({
              code: "invalid_options",
              message: "invalid value for `sql_policy.intersect_mode`",
              hint: Some("expected `upstream` or `bag-all`"),
            })
        }
      _ =>
        return Err({
          code: "invalid_options",
          message: "unknown sql_policy key `\{k}`",
          hint: Some(
            "supported keys: reject_format_specifiers, sqlite_profile, intersect_mode",
          ),
        })
    }
  }
  Ok({ reject_format_specifiers, sqlite_profile, intersect_mode, })
}

///|
fn parse_studio_v2_options(
  options_json : String,
  scope : OptionsScope,
) -> Result[StudioV2Options, OptionError] {
  let pairs = match parse_json_root_object(options_json) {
    Ok(ps) => ps
    Err(e) => return Err(e)
  }
  let mut target : @sql.Dialect? = None
  let mut compact = false
  let mut signature_comment = false
  let mut detailed_lineage = false
  let mut redact_credentials = true
  let mut stop_after : StudioStopAfter = StopSql
  let mut limits = @rq.CompileLimits::default()
  let mut semantic_policy = @semantic.SemanticPolicy::default()
  let mut sql_policy = @sql.SqlPolicy::default()
  for pair in pairs {
    let (k, v) = pair
    match k {
      "limits" =>
        match parse_limits_object(v) {
          Ok(l) => limits = l
          Err(e) => return Err(e)
        }
      "target" =>
        match scope {
          ScopeAnalyze =>
            match v {
              JNull | JStr("") => target = None
              JStr(s) =>
                match parse_optional_dialect(s) {
                  Ok(d) => target = d
                  Err(e) => return Err(e)
                }
              _ =>
                return Err({
                  code: "invalid_options",
                  message: "option `target` must be a string or null",
                  hint: None,
                })
            }
          _ =>
            return Err({
              code: "invalid_options",
              message: "option `target` is not applicable to this operation",
              hint: None,
            })
        }
      "compact" =>
        match scope {
          ScopeAnalyze | ScopeCompare =>
            match expect_bool_field(k, v) {
              Ok(b) => compact = b
              Err(e) => return Err(e)
            }
          ScopeFormat =>
            return Err({
              code: "invalid_options",
              message: "option `compact` is not applicable to format",
              hint: None,
            })
        }
      "signature_comment" =>
        match scope {
          ScopeAnalyze | ScopeCompare =>
            match expect_bool_field(k, v) {
              Ok(b) => signature_comment = b
              Err(e) => return Err(e)
            }
          ScopeFormat =>
            return Err({
              code: "invalid_options",
              message: "option `signature_comment` is not applicable to format",
              hint: None,
            })
        }
      "detailed_lineage" =>
        match scope {
          ScopeAnalyze =>
            match expect_bool_field(k, v) {
              Ok(b) => detailed_lineage = b
              Err(e) => return Err(e)
            }
          _ =>
            return Err({
              code: "invalid_options",
              message: "option `detailed_lineage` is only supported by analyze",
              hint: None,
            })
        }
      "redact_credentials" =>
        match scope {
          ScopeAnalyze =>
            match expect_bool_field(k, v) {
              Ok(b) => redact_credentials = b
              Err(e) => return Err(e)
            }
          _ =>
            return Err({
              code: "invalid_options",
              message: "option `redact_credentials` is only supported by analyze",
              hint: None,
            })
        }
      "stop_after" =>
        match scope {
          ScopeAnalyze =>
            match v {
              JNull | JStr("sql") => stop_after = StopSql
              JStr("parse") => stop_after = StopParse
              JStr("resolve") => stop_after = StopResolve
              JStr("lineage") => stop_after = StopLineage
              _ =>
                return Err({
                  code: "invalid_options",
                  message: "invalid value for `stop_after`",
                  hint: Some("expected `parse`, `resolve`, `lineage`, or `sql`"),
                })
            }
          _ =>
            return Err({
              code: "invalid_options",
              message: "option `stop_after` is only supported by analyze",
              hint: None,
            })
        }
      "semantic_policy" =>
        match scope {
          ScopeAnalyze | ScopeCompare =>
            match parse_semantic_policy_object(v) {
              Ok(p) => semantic_policy = p
              Err(e) => return Err(e)
            }
          ScopeFormat =>
            return Err({
              code: "invalid_options",
              message: "option `semantic_policy` is not applicable to format",
              hint: None,
            })
        }
      "sql_policy" =>
        match scope {
          ScopeAnalyze | ScopeCompare =>
            match parse_sql_policy_object(v) {
              Ok(p) => sql_policy = p
              Err(e) => return Err(e)
            }
          ScopeFormat =>
            return Err({
              code: "invalid_options",
              message: "option `sql_policy` is not applicable to format",
              hint: None,
            })
        }
      _ =>
        return Err({
          code: "invalid_options",
          message: "unknown option `\{k}`",
          hint: None,
        })
    }
  }
  Ok({
    target,
    compact,
    signature_comment,
    detailed_lineage,
    redact_credentials,
    stop_after,
    limits,
    semantic_policy,
    sql_policy,
  })
}

///|
fn sqlite_profile_str(p : @sql.SqliteProfile) -> String {
  match p {
    Minimal => "minimal"
    MathExtensions => "math"
    MathAndRegexp => "math-regexp"
  }
}

///|
fn intersect_mode_str(m : @sql.IntersectMode) -> String {
  match m {
    Upstream => "upstream"
    BagAll => "bag-all"
  }
}

///|
fn policies_to_json(
  sem : @semantic.SemanticPolicy,
  sql_pol : @sql.SqlPolicy,
) -> String {
  let sb = StringBuilder()
  sb.write_string("{\"semantic\":{\"strict_duplicate_aliases\":")
  sb.write_string(if sem.strict_duplicate_aliases { "true" } else { "false" })
  sb.write_string(",\"strict_return_types\":")
  sb.write_string(if sem.strict_return_types { "true" } else { "false" })
  sb.write_string(",\"first_last_explicit_frames\":")
  sb.write_string(if sem.first_last_explicit_frames { "true" } else { "false" })
  sb.write_string("},\"sql\":{\"reject_format_specifiers\":")
  sb.write_string(
    if sql_pol.reject_format_specifiers {
      "true"
    } else {
      "false"
    },
  )
  sb.write_string(",\"sqlite_profile\":")
  write_json_string(sb, sqlite_profile_str(sql_pol.sqlite_profile))
  sb.write_string(",\"intersect_mode\":")
  write_json_string(sb, intersect_mode_str(sql_pol.intersect_mode))
  sb.write_string("}}")
  sb.to_string()
}
