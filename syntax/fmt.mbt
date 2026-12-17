///|
priv struct Formatter {
  comments : Array[Comment]
  mut comment_idx : Int32
  out : StringBuilder
}

///|
fn Formatter::new(comments : Array[Comment]) -> Formatter {
  { comments, comment_idx: 0, out: StringBuilder(), }
}

///|
fn write_indent(sb : StringBuilder, indent : Int32) -> Unit {
  for _ in 0..<indent {
    sb.write_string("  ")
  }
}

///|
fn trim_trailing_ws(s : String) -> String {
  let chars : Array[Char] = []
  for ch in s {
    chars.push(ch)
  }
  let mut end = chars.length()
  while end > 0 &&
        (
          chars[end - 1] == ' ' ||
          chars[end - 1] == '\t' ||
          chars[end - 1] == '\r'
        ) {
    end -= 1
  }
  let sb = StringBuilder()
  for i in 0..<end {
    sb.write_char(chars[i])
  }
  sb.to_string()
}

///|
fn format_comment_text(comment : Comment) -> String {
  let prefix = match comment.kind {
    Line => "#"
    Doc => "#!"
  }
  let cleaned = trim_trailing_ws(comment.text)
  if cleaned.is_empty() {
    prefix
  } else {
    let mut starts_with_space = false
    for ch in cleaned {
      starts_with_space = ch == ' ' || ch == '\t'
      break
    }
    if starts_with_space {
      prefix + cleaned
    } else {
      prefix + " " + cleaned
    }
  }
}

///|
fn Formatter::emit_leading_comments(
  self : Formatter,
  before_byte : Int32,
  indent : Int32,
) -> Unit {
  while self.comment_idx < self.comments.length() &&
        self.comments[self.comment_idx].span.start < before_byte {
    let c = self.comments[self.comment_idx]
    self.comment_idx += 1
    write_indent(self.out, indent)
    self.out.write_string(format_comment_text(c))
    self.out.write_char('\n')
  }
}

///|
fn Formatter::emit_inline_comment(
  self : Formatter,
  node_end : Int32,
  upper_bound : Int32?,
) -> Unit {
  if self.comment_idx < self.comments.length() {
    let c = self.comments[self.comment_idx]
    let within_bound = match upper_bound {
      Some(limit) => c.span.end <= limit
      None => true
    }
    if c.is_inline && c.span.start >= node_end && within_bound {
      self.comment_idx += 1
      self.out.write_string("  ")
      self.out.write_string(format_comment_text(c))
    }
  }
}

///|
/// Words the lexer or parser treats specially when they appear as bare
/// identifiers. Binding names, call heads, and path segments spelled like these
/// must stay backtick-quoted, otherwise re-parsing the formatted output can turn
/// them into literals, statement keywords (`let`, `prql`, `module`), pipeline
/// tails (`into name`), `case [...]` blocks, lambdas (`func`), or the `in`
/// operator.
fn is_reserved_ident_word(s : String) -> Bool {
  match s {
    "true"
    | "false"
    | "null"
    | "let"
    | "type"
    | "import"
    | "into"
    | "prql"
    | "module"
    | "case"
    | "func"
    | "in" => true
    _ => false
  }
}

///|
fn is_plain_ident(s : String) -> Bool {
  if s.is_empty() || is_reserved_ident_word(s) {
    return false
  }
  let mut first = true
  for ch in s {
    if first {
      if !is_ident_start(ch) {
        return false
      }
      first = false
    } else if !is_ident_continue(ch) {
      return false
    }
  }
  true
}

///|
fn format_ident_part(s : String) -> String {
  if is_plain_ident(s) {
    s
  } else {
    "`" + s + "`"
  }
}

///|
fn format_ident_path(parts : Array[String]) -> String {
  let sb = StringBuilder()
  for i in 0..<parts.length() {
    if i > 0 {
      sb.write_char('.')
    }
    // A bare `*` (all columns, `rel.*`) lexes as the `Star` token, which the
    // parser maps to the same identifier segment as `` `*` ``.
    if parts[i] == "*" {
      sb.write_char('*')
    } else {
      sb.write_string(format_ident_part(parts[i]))
    }
  }
  sb.to_string()
}

///|
/// Positional call arguments may only use a bare `*` when it is the sole first
/// argument; elsewhere `f a *` would re-parse as multiplication.
fn format_call_arg_ident(parts : Array[String], bare_star_ok : Bool) -> String {
  if parts is ["*"] && !bare_star_ok {
    "`*`"
  } else {
    format_ident_path(parts)
  }
}

///|
fn write_escaped_string_body(
  sb : StringBuilder,
  s : String,
  quote : Char,
  escape_braces : Bool,
) -> Unit {
  for ch in s {
    let code = ch.to_int()
    match ch {
      _ if ch == quote => {
        sb.write_char('\\')
        sb.write_char(ch)
      }
      '\\' => sb.write_string("\\\\")
      '\n' => sb.write_string("\\n")
      '\r' => sb.write_string("\\r")
      '\t' => sb.write_string("\\t")
      '\b' => sb.write_string("\\b")
      '\u{000C}' => sb.write_string("\\f")
      '{' if escape_braces => sb.write_string("{{")
      '}' if escape_braces => sb.write_string("}}")
      _ if code < 0x20 => {
        let hex_digit = fn(d : Int32) -> Char {
          if d < 10 {
            ('0'.to_int() + d).unsafe_to_char()
          } else {
            ('a'.to_int() + d - 10).unsafe_to_char()
          }
        }
        sb.write_string("\\u{")
        sb.write_char(hex_digit((code >> 4) & 0xF))
        sb.write_char(hex_digit(code & 0xF))
        sb.write_char('}')
      }
      _ => sb.write_char(ch)
    }
  }
}

///|
fn format_string_literal(s : String) -> String {
  let mut single_quotes = 0
  let mut double_quotes = 0
  for ch in s {
    match ch {
      '\'' => single_quotes += 1
      '"' => double_quotes += 1
      _ => ()
    }
  }
  let quote = if single_quotes < double_quotes { '\'' } else { '"' }
  let sb = StringBuilder()
  sb.write_char(quote)
  write_escaped_string_body(sb, s, quote, false)
  sb.write_char(quote)
  sb.to_string()
}

///|
fn contains_char(s : String, target : Char) -> Bool {
  for ch in s {
    if ch == target {
      return true
    }
  }
  false
}

///|
fn first_and_last_char(s : String) -> (Char?, Char?) {
  let mut first : Char? = None
  let mut last : Char? = None
  for ch in s {
    if first is None {
      first = Some(ch)
    }
    last = Some(ch)
  }
  (first, last)
}

///|
fn longest_char_run(s : String, target : Char) -> Int32 {
  let mut best = 0
  let mut run = 0
  for ch in s {
    if ch == target {
      run += 1
      if run > best {
        best = run
      }
    } else {
      run = 0
    }
  }
  best
}

///|
/// Pick a raw-string delimiter that the lexer will close exactly at the end of
/// `s`: the quote character must not start or end the body (the lexer would
/// fold it into the delimiter), and the delimiter must be longer than any run
/// of that quote inside the body. Two quotes are reserved for the empty string,
/// so multi-quote delimiters start at three.
fn raw_string_delimiter(s : String) -> String? {
  let (first, last) = first_and_last_char(s)
  let mut best_quote = '"'
  let mut best_count : Int32? = None
  for quote in ['"', '\''] {
    if first == Some(quote) || last == Some(quote) {
      continue
    }
    let run = longest_char_run(s, quote)
    let count = if run == 0 { 1 } else if run + 1 < 3 { 3 } else { run + 1 }
    if best_count is None || (best_count is Some(best) && count < best) {
      best_quote = quote
      best_count = Some(count)
    }
  }
  guard best_count is Some(count) else { return None }
  let sb = StringBuilder()
  for _ in 0..<count {
    sb.write_char(best_quote)
  }
  Some(sb.to_string())
}

///|
fn format_raw_string_literal(s : String) -> String {
  if s.is_empty() {
    return "r\"\""
  }
  match raw_string_delimiter(s) {
    Some(delim) => "r" + delim + s + delim
    // No raw delimiter can represent a body that starts with one quote kind
    // and ends with the other; an escaped plain string has the same value.
    None => format_string_literal(s)
  }
}

///|
fn format_interp_string(
  prefix : String,
  items : Array[InterpolateItem],
) -> String {
  let sb = StringBuilder()
  sb.write_string(prefix)
  sb.write_char('"')
  for item in items {
    match item {
      Literal(s) => write_escaped_string_body(sb, s, '"', true)
      Expr(expr, fmt_spec) => {
        sb.write_char('{')
        sb.write_string(format_expr(expr, 0, true))
        match fmt_spec {
          Some(f) => {
            sb.write_char(':')
            sb.write_string(f)
          }
          None => ()
        }
        sb.write_char('}')
      }
    }
  }
  sb.write_char('"')
  sb.to_string()
}

///|
fn format_literal(lit : Literal) -> String {
  match lit {
    Null => "null"
    Bool(true) => "true"
    Bool(false) => "false"
    Int(s) => s
    Float(s) => s
    String(s) => format_string_literal(s)
    RawString(s) => format_raw_string_literal(s)
    Date(s) => "@" + s
    Time(s) => "@" + s
    Timestamp(s) => "@" + s
    ValueAndUnit(v, u) => v + u
  }
}

///|
fn format_type_expr(ty : TypeExpr) -> String {
  match ty.kind {
    Named(parts) => format_ident_path(parts)
    Tuple(fields) => {
      if fields.is_empty() {
        return "{}"
      }
      let sb = StringBuilder()
      sb.write_char('{')
      for i in 0..<fields.length() {
        if i > 0 {
          sb.write_string(", ")
        }
        match fields[i] {
          Single(Some(name), fty) => {
            sb.write_string(format_ident_part(name))
            sb.write_string(" = ")
            sb.write_string(format_type_expr(fty))
          }
          Single(None, fty) => sb.write_string(format_type_expr(fty))
          Wildcard => sb.write_string("..")
        }
      }
      sb.write_char('}')
      sb.to_string()
    }
    Array(None) => "[]"
    Array(Some(elem)) => "[" + format_type_expr(elem) + "]"
    Func(None, None) => "func"
    Func(Some(params), Some(ret)) => {
      let sb = StringBuilder()
      sb.write_string("func")
      for p in params {
        sb.write_char(' ')
        sb.write_string(format_type_expr(p))
      }
      sb.write_string(" -> ")
      sb.write_string(format_type_expr(ret))
      sb.to_string()
    }
    Func(Some(params), None) => {
      let sb = StringBuilder()
      sb.write_string("func")
      for p in params {
        sb.write_char(' ')
        sb.write_string(format_type_expr(p))
      }
      sb.to_string()
    }
    Func(None, Some(ret)) => "func -> " + format_type_expr(ret)
  }
}

///|
fn format_func_param(param : FuncParam) -> String {
  let sb = StringBuilder()
  sb.write_string(format_ident_part(param.name))
  match param.default_value {
    Some(dv) => {
      sb.write_char(':')
      sb.write_string(format_expr(dv, 0, true))
    }
    None => ()
  }
  match param.ty {
    Some(t) => {
      sb.write_string(" <")
      sb.write_string(t)
      sb.write_char('>')
    }
    None => ()
  }
  sb.to_string()
}

///|
fn needs_binary_child_parens(
  parent_op : BinaryOp,
  child : Expr,
  is_right : Bool,
) -> Bool {
  match child.kind {
    Paren(_) => false
    Binary(child_op, _, _) => {
      let p_prec = parent_op.precedence()
      let c_prec = child_op.precedence()
      if c_prec < p_prec {
        true
      } else if c_prec == p_prec {
        if parent_op == Pow {
          !is_right
        } else {
          is_right
        }
      } else {
        false
      }
    }
    FuncCall(_, _, _) | Pipeline(_) | Func(_, _, _, _) | Assign(_, _) => true
    _ => false
  }
}

///|
fn is_relational_transform(expr : Expr) -> Bool {
  match expr.kind {
    FuncCall({ kind: Ident([name]), .. }, _, _) =>
      match name {
        "from"
        | "filter"
        | "derive"
        | "select"
        | "sort"
        | "take"
        | "group"
        | "aggregate"
        | "join"
        | "window"
        | "append"
        | "remove"
        | "intersect"
        | "loop" => true
        _ => false
      }
    _ => false
  }
}

///|
fn stage_needs_explicit_pipe(expr : Expr) -> Bool {
  match expr.kind {
    // Leading tokens that `parse_binary_tail(..., allow_multiline_infix=true)`
    // would consume as a multiline binary operator continuing the previous stage:
    Unary(Pos | Neg | EqSelf, _) => true
    Ident(["*"]) => true
    FuncCall({ kind: Ident(["in"]), .. }, _, _) | Ident(["in"]) => true
    // A line that starts with `from` begins a new statement unless it is
    // continued with an explicit `|`.
    FuncCall({ kind: Ident(["from"]), .. }, _, _) | Ident(["from"]) => true
    // Left-recursive expressions whose leftmost printed token is one of the above
    // (`Paren` prints `(` first, so it never penetrates into `inner`).
    Binary(op, lhs, _) =>
      if needs_binary_child_parens(op, lhs, false) {
        false
      } else {
        stage_needs_explicit_pipe(lhs)
      }
    Range(Some(start), _) => stage_needs_explicit_pipe(start)
    FuncCall(callee, _, _) => stage_needs_explicit_pipe(callee)
    _ => false
  }
}

///|
fn format_paren_pipeline(stages : Array[Expr], indent : Int32) -> String {
  let mut has_relational = false
  for stage in stages {
    if is_relational_transform(stage) {
      has_relational = true
      break
    }
  }
  if !has_relational {
    let inline = StringBuilder()
    inline.write_char('(')
    let mut multiline = false
    for i in 0..<stages.length() {
      if i > 0 {
        inline.write_string(" | ")
      }
      let rendered = format_expr(stages[i], indent, true)
      if contains_char(rendered, '\n') {
        multiline = true
      }
      inline.write_string(rendered)
    }
    inline.write_char(')')
    let inline_str = inline.to_string()
    if !multiline && inline_str.length() <= 72 {
      return inline_str
    }
  }
  let sb = StringBuilder()
  sb.write_string("(\n")
  for i in 0..<stages.length() {
    write_indent(sb, indent + 1)
    if i > 0 && (!has_relational || stage_needs_explicit_pipe(stages[i])) {
      sb.write_string("| ")
    }
    sb.write_string(format_expr(stages[i], indent + 1, false))
    sb.write_char('\n')
  }
  write_indent(sb, indent)
  sb.write_char(')')
  sb.to_string()
}

///|
fn format_expr(expr : Expr, indent : Int32, inline_pipe : Bool) -> String {
  match expr.kind {
    Ident(parts) => format_ident_path(parts)
    Literal(lit) => format_literal(lit)
    FString(items) => format_interp_string("f", items)
    SString(items) => format_interp_string("s", items)
    Param(p) => "$" + p
    Unary(op, inner) => {
      let inner_str = format_expr(inner, indent, true)
      let wrap = match inner.kind {
        Binary(_, _, _)
        | Range(_, _)
        | FuncCall(_, _, _)
        | Pipeline(_)
        | Func(_, _, _, _)
        | Assign(_, _) => true
        _ => false
      }
      if wrap {
        op.symbol() + "(" + inner_str + ")"
      } else {
        let needs_space = match (op, inner.kind) {
          (Not, Unary(EqSelf, _)) | (EqSelf, Unary(EqSelf, _)) => true
          _ => false
        }
        if needs_space {
          op.symbol() + " " + inner_str
        } else {
          op.symbol() + inner_str
        }
      }
    }
    Binary(op, lhs, rhs) => {
      let lhs_raw = format_expr(lhs, indent, true)
      let rhs_raw = format_expr(rhs, indent, true)
      let lhs_str = if needs_binary_child_parens(op, lhs, false) {
        "(" + lhs_raw + ")"
      } else {
        lhs_raw
      }
      let rhs_str = if needs_binary_child_parens(op, rhs, true) {
        "(" + rhs_raw + ")"
      } else {
        rhs_raw
      }
      lhs_str + " " + op.symbol() + " " + rhs_str
    }
    Range(start, end) => {
      let sb = StringBuilder()
      match start {
        Some(s) => sb.write_string(format_expr(s, indent, true))
        None => ()
      }
      sb.write_string("..")
      match end {
        Some(e) => sb.write_string(format_expr(e, indent, true))
        None => ()
      }
      sb.to_string()
    }
    Tuple(items) => format_tuple(items, indent)
    Array(items) => format_array(items, indent)
    Assign(name, value) =>
      format_ident_part(name) + " = " + format_expr(value, indent, true)
    FuncCall(callee, args, named_args) => {
      let sb = StringBuilder()
      match callee.kind {
        Ident(parts) => sb.write_string(format_call_arg_ident(parts, false))
        _ => sb.write_string(format_expr(callee, indent, true))
      }
      for narg in named_args {
        sb.write_char(' ')
        sb.write_string(format_ident_part(narg.name))
        sb.write_char(':')
        sb.write_string(format_expr(narg.value, indent, true))
      }
      for i in 0..<args.length() {
        let arg = args[i]
        sb.write_char(' ')
        match arg.kind {
          Assign(alias_name, val) => {
            sb.write_string(format_ident_part(alias_name))
            sb.write_char('=')
            sb.write_string(format_expr(val, indent, true))
          }
          Ident(parts) => {
            let bare_star_ok = named_args.is_empty() &&
              i == 0 &&
              args.length() == 1
            sb.write_string(format_call_arg_ident(parts, bare_star_ok))
          }
          _ => sb.write_string(format_expr(arg, indent, true))
        }
      }
      sb.to_string()
    }
    Func(pos_params, named_params, ret_ty, body) => {
      let sb = StringBuilder()
      let mut first = true
      for p in pos_params {
        if !first {
          sb.write_char(' ')
        }
        first = false
        sb.write_string(format_func_param(p))
      }
      for p in named_params {
        if !first {
          sb.write_char(' ')
        }
        first = false
        sb.write_string(format_func_param(p))
      }
      if !first {
        sb.write_char(' ')
      }
      sb.write_string("->")
      match ret_ty {
        Some(t) => {
          sb.write_string(" <")
          sb.write_string(t)
          sb.write_char('>')
        }
        None => ()
      }
      sb.write_char(' ')
      sb.write_string(format_expr(body, indent, true))
      sb.to_string()
    }
    Pipeline(stages) =>
      if inline_pipe {
        let sb = StringBuilder()
        for i in 0..<stages.length() {
          if i > 0 {
            sb.write_string(" | ")
          }
          sb.write_string(format_expr(stages[i], indent, true))
        }
        sb.to_string()
      } else {
        let sb = StringBuilder()
        for i in 0..<stages.length() {
          if i > 0 {
            sb.write_char('\n')
            write_indent(sb, indent)
            if stage_needs_explicit_pipe(stages[i]) {
              sb.write_string("| ")
            }
          }
          sb.write_string(format_expr(stages[i], indent, false))
        }
        sb.to_string()
      }
    Case(branches) => {
      let sb = StringBuilder()
      sb.write_string("case [\n")
      for b in branches {
        write_indent(sb, indent + 1)
        sb.write_string(format_expr(b.condition, indent + 1, true))
        sb.write_string(" => ")
        sb.write_string(format_expr(b.value, indent + 1, true))
        sb.write_string(",\n")
      }
      write_indent(sb, indent)
      sb.write_char(']')
      sb.to_string()
    }
    Paren(inner) =>
      match inner.kind {
        Pipeline(stages) => format_paren_pipeline(stages, indent)
        _ => {
          let rendered = format_expr(inner, indent, true)
          if contains_char(rendered, '\n') {
            let sb = StringBuilder()
            sb.write_string("(\n")
            write_indent(sb, indent + 1)
            sb.write_string(format_expr(inner, indent + 1, true))
            sb.write_char('\n')
            write_indent(sb, indent)
            sb.write_char(')')
            sb.to_string()
          } else {
            "(" + rendered + ")"
          }
        }
      }
  }
}

///|
fn format_tuple(items : Array[Expr], indent : Int32) -> String {
  if items.is_empty() {
    return "{}"
  }
  let mut has_assign = false
  let mut assign_count = 0
  let single_parts : Array[String] = []
  let mut total_len = 2
  let mut any_multiline = false
  for item in items {
    match item.kind {
      Assign(_, _) => {
        has_assign = true
        assign_count += 1
      }
      _ => ()
    }
    let rendered = format_expr(item, indent, true)
    if contains_char(rendered, '\n') {
      any_multiline = true
    }
    total_len += rendered.length() + 2
    single_parts.push(rendered)
  }
  let use_multiline = any_multiline ||
    items.length() > 3 ||
    (has_assign && assign_count > 1) ||
    total_len > 60
  if !use_multiline {
    let sb = StringBuilder()
    sb.write_char('{')
    for i in 0..<single_parts.length() {
      if i > 0 {
        sb.write_string(", ")
      }
      sb.write_string(single_parts[i])
    }
    sb.write_char('}')
    sb.to_string()
  } else {
    let sb = StringBuilder()
    sb.write_string("{\n")
    for item in items {
      write_indent(sb, indent + 1)
      sb.write_string(format_expr(item, indent + 1, true))
      sb.write_string(",\n")
    }
    write_indent(sb, indent)
    sb.write_char('}')
    sb.to_string()
  }
}

///|
fn format_array(items : Array[Expr], indent : Int32) -> String {
  if items.is_empty() {
    return "[]"
  }
  let single_parts : Array[String] = []
  let mut total_len = 2
  let mut any_multiline = false
  for item in items {
    let rendered = format_expr(item, indent, true)
    if contains_char(rendered, '\n') {
      any_multiline = true
    }
    total_len += rendered.length() + 2
    single_parts.push(rendered)
  }
  let use_multiline = any_multiline || total_len > 60
  if !use_multiline {
    let sb = StringBuilder()
    sb.write_char('[')
    for i in 0..<single_parts.length() {
      if i > 0 {
        sb.write_string(", ")
      }
      sb.write_string(single_parts[i])
    }
    sb.write_char(']')
    sb.to_string()
  } else {
    let sb = StringBuilder()
    sb.write_string("[\n")
    for item in items {
      write_indent(sb, indent + 1)
      sb.write_string(format_expr(item, indent + 1, true))
      sb.write_string(",\n")
    }
    write_indent(sb, indent)
    sb.write_char(']')
    sb.to_string()
  }
}

///|
fn Formatter::emit_pipeline_with_comments(
  self : Formatter,
  stages : Array[Expr],
  indent : Int32,
  stmt_upper_bound : Int32?,
) -> Unit {
  for i in 0..<stages.length() {
    let stage = stages[i]
    self.emit_leading_comments(stage.span.start, indent)
    write_indent(self.out, indent)
    if i > 0 && stage_needs_explicit_pipe(stage) {
      self.out.write_string("| ")
    }
    self.out.write_string(format_expr(stage, indent, false))
    let next_bound = if i + 1 < stages.length() {
      Some(stages[i + 1].span.start)
    } else {
      stmt_upper_bound
    }
    self.emit_inline_comment(stage.span.end, next_bound)
    self.out.write_char('\n')
  }
}

///|
fn Formatter::emit_stmt(
  self : Formatter,
  stmt : Stmt,
  indent : Int32,
  next_stmt_start : Int32?,
) -> Unit {
  self.emit_leading_comments(stmt.span.start, indent)
  for ann in stmt.annotations {
    write_indent(self.out, indent)
    self.out.write_string("@{")
    match ann.expr.kind {
      Tuple(items) =>
        for i in 0..<items.length() {
          if i > 0 {
            self.out.write_string(", ")
          }
          self.out.write_string(format_expr(items[i], indent, true))
        }
      _ => self.out.write_string(format_expr(ann.expr, indent, true))
    }
    self.out.write_string("}\n")
  }
  match stmt.kind {
    PrqlHeader(args) => {
      write_indent(self.out, indent)
      self.out.write_string("prql")
      for arg in args {
        self.out.write_char(' ')
        self.out.write_string(format_ident_part(arg.name))
        self.out.write_char(':')
        self.out.write_string(format_expr(arg.value, indent, true))
      }
      self.emit_inline_comment(stmt.span.end, next_stmt_start)
      self.out.write_char('\n')
    }
    VarDef(name, value, Let) => {
      write_indent(self.out, indent)
      self.out.write_string("let ")
      self.out.write_string(format_ident_part(name))
      self.out.write_string(" = ")
      match value.kind {
        Pipeline(stages) => {
          self.out.write_string("(\n")
          self.emit_pipeline_with_comments(
            stages,
            indent + 1,
            Some(stmt.span.end),
          )
          write_indent(self.out, indent)
          self.out.write_char(')')
        }
        Paren({ kind: Pipeline(stages), .. }) => {
          self.out.write_string("(\n")
          self.emit_pipeline_with_comments(
            stages,
            indent + 1,
            Some(stmt.span.end),
          )
          write_indent(self.out, indent)
          self.out.write_char(')')
        }
        _ => self.out.write_string(format_expr(value, indent, true))
      }
      self.emit_inline_comment(stmt.span.end, next_stmt_start)
      self.out.write_char('\n')
    }
    VarDef(name, value, Into) => {
      match value.kind {
        Pipeline(stages) =>
          self.emit_pipeline_with_comments(stages, indent, Some(stmt.span.end))
        _ => {
          write_indent(self.out, indent)
          self.out.write_string(format_expr(value, indent, false))
          self.out.write_char('\n')
        }
      }
      write_indent(self.out, indent)
      self.out.write_string("into ")
      self.out.write_string(format_ident_part(name))
      self.emit_inline_comment(stmt.span.end, next_stmt_start)
      self.out.write_char('\n')
    }
    ModuleDef(name, body) => {
      write_indent(self.out, indent)
      self.out.write_string("module ")
      self.out.write_string(format_ident_part(name))
      self.out.write_string(" {\n")
      self.emit_stmt_list(body, indent + 1)
      write_indent(self.out, indent)
      self.out.write_char('}')
      self.emit_inline_comment(stmt.span.end, next_stmt_start)
      self.out.write_char('\n')
    }
    TypeDef(name, ty) => {
      write_indent(self.out, indent)
      self.out.write_string("type ")
      self.out.write_string(format_ident_part(name))
      self.out.write_string(" = ")
      self.out.write_string(format_type_expr(ty))
      self.emit_inline_comment(stmt.span.end, next_stmt_start)
      self.out.write_char('\n')
    }
    Import(alias_opt, path) => {
      write_indent(self.out, indent)
      self.out.write_string("import ")
      match alias_opt {
        Some(a) => {
          self.out.write_string(format_ident_part(a))
          self.out.write_string(" = ")
        }
        None => ()
      }
      self.out.write_string(format_ident_path(path))
      self.emit_inline_comment(stmt.span.end, next_stmt_start)
      self.out.write_char('\n')
    }
    Query(expr) =>
      match expr.kind {
        Pipeline(stages) =>
          self.emit_pipeline_with_comments(stages, indent, next_stmt_start)
        _ => {
          write_indent(self.out, indent)
          self.out.write_string(format_expr(expr, indent, false))
          self.emit_inline_comment(stmt.span.end, next_stmt_start)
          self.out.write_char('\n')
        }
      }
  }
}

///|
fn Formatter::emit_stmt_list(
  self : Formatter,
  stmts : Array[Stmt],
  indent : Int32,
) -> Unit {
  for i in 0..<stmts.length() {
    if i > 0 {
      self.out.write_char('\n')
    }
    let next_start = if i + 1 < stmts.length() {
      Some(stmts[i + 1].span.start)
    } else {
      None
    }
    self.emit_stmt(stmts[i], indent, next_start)
  }
}

///|
/// Format a parsed PRQL `Program` into canonical, idempotent PRQL source text.
pub fn format_program(program : Program) -> String {
  let f = Formatter::new(program.comments)
  f.emit_stmt_list(program.stmts, 0)
  // Emit any trailing comments at the end of the file.
  while f.comment_idx < f.comments.length() {
    let c = f.comments[f.comment_idx]
    f.comment_idx += 1
    f.out.write_string(format_comment_text(c))
    f.out.write_char('\n')
  }
  f.out.to_string()
}

///|
/// Parse and canonically format PRQL source text with default safety limits.
pub fn format(source : String) -> Result[String, SyntaxError] {
  format_with_limits(source, ParseLimits::default())
}

///|
/// Parse and canonically format PRQL source text with explicit safety limits.
pub fn format_with_limits(
  source : String,
  limits : ParseLimits,
) -> Result[String, SyntaxError] {
  match parse_with_limits(source, limits) {
    Ok(program) => Ok(format_program(program))
    Err(e) => Err(e)
  }
}
