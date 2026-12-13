///|
fn write_json_string(sb : StringBuilder, s : String) -> Unit {
  sb.write_char('"')
  for ch in s {
    let code = ch.to_int()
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
fn write_span_json(sb : StringBuilder, span : Span) -> Unit {
  sb.write_string("{\"start\":")
  sb.write_string(span.start.to_string())
  sb.write_string(",\"end\":")
  sb.write_string(span.end.to_string())
  sb.write_char('}')
}

///|
fn write_comment_json(sb : StringBuilder, comment : Comment) -> Unit {
  sb.write_string("{\"kind\":")
  let kind_str = match comment.kind {
    Line => "line"
    Doc => "doc"
  }
  write_json_string(sb, kind_str)
  sb.write_string(",\"text\":")
  write_json_string(sb, comment.text)
  sb.write_string(",\"line\":")
  sb.write_string(comment.line.to_string())
  sb.write_string(",\"is_inline\":")
  sb.write_string(if comment.is_inline { "true" } else { "false" })
  sb.write_string(",\"span\":")
  write_span_json(sb, comment.span)
  sb.write_char('}')
}

///|
fn write_named_arg_json(sb : StringBuilder, arg : NamedArg) -> Unit {
  sb.write_string("{\"name\":")
  write_json_string(sb, arg.name)
  sb.write_string(",\"value\":")
  write_expr_json(sb, arg.value)
  sb.write_string(",\"span\":")
  write_span_json(sb, arg.span)
  sb.write_char('}')
}

///|
fn write_annotation_json(sb : StringBuilder, ann : Annotation) -> Unit {
  sb.write_string("{\"expr\":")
  write_expr_json(sb, ann.expr)
  sb.write_string(",\"span\":")
  write_span_json(sb, ann.span)
  sb.write_char('}')
}

///|
fn write_func_param_json(sb : StringBuilder, param : FuncParam) -> Unit {
  sb.write_string("{\"name\":")
  write_json_string(sb, param.name)
  sb.write_string(",\"ty\":")
  match param.ty {
    Some(t) => write_json_string(sb, t)
    None => sb.write_string("null")
  }
  sb.write_string(",\"default\":")
  match param.default_value {
    Some(v) => write_expr_json(sb, v)
    None => sb.write_string("null")
  }
  sb.write_string(",\"span\":")
  write_span_json(sb, param.span)
  sb.write_char('}')
}

///|
fn write_interp_items_json(
  sb : StringBuilder,
  items : Array[InterpolateItem],
) -> Unit {
  sb.write_char('[')
  for i in 0..<items.length() {
    if i > 0 {
      sb.write_char(',')
    }
    match items[i] {
      Literal(s) => {
        sb.write_string("{\"kind\":\"literal\",\"value\":")
        write_json_string(sb, s)
        sb.write_char('}')
      }
      Expr(expr, fmt_spec) => {
        sb.write_string("{\"kind\":\"expr\",\"expr\":")
        write_expr_json(sb, expr)
        sb.write_string(",\"format\":")
        match fmt_spec {
          Some(f) => write_json_string(sb, f)
          None => sb.write_string("null")
        }
        sb.write_char('}')
      }
    }
  }
  sb.write_char(']')
}

///|
fn write_expr_json(sb : StringBuilder, expr : Expr) -> Unit {
  sb.write_char('{')
  match expr.kind {
    Ident(parts) => {
      sb.write_string("\"kind\":\"ident\",\"parts\":[")
      for i in 0..<parts.length() {
        if i > 0 {
          sb.write_char(',')
        }
        write_json_string(sb, parts[i])
      }
      sb.write_char(']')
    }
    Literal(lit) => {
      sb.write_string("\"kind\":\"literal\",")
      match lit {
        Null => sb.write_string("\"literal_kind\":\"null\",\"value\":null")
        Bool(b) => {
          sb.write_string("\"literal_kind\":\"bool\",\"value\":")
          sb.write_string(if b { "true" } else { "false" })
        }
        Int(s) => {
          sb.write_string("\"literal_kind\":\"int\",\"value\":")
          write_json_string(sb, s)
        }
        Float(s) => {
          sb.write_string("\"literal_kind\":\"float\",\"value\":")
          write_json_string(sb, s)
        }
        String(s) => {
          sb.write_string("\"literal_kind\":\"string\",\"value\":")
          write_json_string(sb, s)
        }
        RawString(s) => {
          sb.write_string("\"literal_kind\":\"raw_string\",\"value\":")
          write_json_string(sb, s)
        }
        Date(s) => {
          sb.write_string("\"literal_kind\":\"date\",\"value\":")
          write_json_string(sb, s)
        }
        Time(s) => {
          sb.write_string("\"literal_kind\":\"time\",\"value\":")
          write_json_string(sb, s)
        }
        Timestamp(s) => {
          sb.write_string("\"literal_kind\":\"timestamp\",\"value\":")
          write_json_string(sb, s)
        }
        ValueAndUnit(v, u) => {
          sb.write_string("\"literal_kind\":\"interval\",\"value\":")
          write_json_string(sb, v)
          sb.write_string(",\"unit\":")
          write_json_string(sb, u)
        }
      }
    }
    FString(items) => {
      sb.write_string("\"kind\":\"f_string\",\"items\":")
      write_interp_items_json(sb, items)
    }
    SString(items) => {
      sb.write_string("\"kind\":\"s_string\",\"items\":")
      write_interp_items_json(sb, items)
    }
    Param(p) => {
      sb.write_string("\"kind\":\"param\",\"name\":")
      write_json_string(sb, p)
    }
    Unary(op, inner) => {
      sb.write_string("\"kind\":\"unary\",\"op\":")
      write_json_string(sb, op.symbol())
      sb.write_string(",\"expr\":")
      write_expr_json(sb, inner)
    }
    Binary(op, lhs, rhs) => {
      sb.write_string("\"kind\":\"binary\",\"op\":")
      write_json_string(sb, op.symbol())
      sb.write_string(",\"left\":")
      write_expr_json(sb, lhs)
      sb.write_string(",\"right\":")
      write_expr_json(sb, rhs)
    }
    Range(start, end) => {
      sb.write_string("\"kind\":\"range\",\"start\":")
      match start {
        Some(s) => write_expr_json(sb, s)
        None => sb.write_string("null")
      }
      sb.write_string(",\"end\":")
      match end {
        Some(e) => write_expr_json(sb, e)
        None => sb.write_string("null")
      }
    }
    Tuple(items) => {
      sb.write_string("\"kind\":\"tuple\",\"items\":[")
      for i in 0..<items.length() {
        if i > 0 {
          sb.write_char(',')
        }
        write_expr_json(sb, items[i])
      }
      sb.write_char(']')
    }
    Array(items) => {
      sb.write_string("\"kind\":\"array\",\"items\":[")
      for i in 0..<items.length() {
        if i > 0 {
          sb.write_char(',')
        }
        write_expr_json(sb, items[i])
      }
      sb.write_char(']')
    }
    Assign(name, value) => {
      sb.write_string("\"kind\":\"assign\",\"alias\":")
      write_json_string(sb, name)
      sb.write_string(",\"expr\":")
      write_expr_json(sb, value)
    }
    FuncCall(callee, args, named_args) => {
      sb.write_string("\"kind\":\"func_call\",\"name\":")
      write_expr_json(sb, callee)
      sb.write_string(",\"args\":[")
      for i in 0..<args.length() {
        if i > 0 {
          sb.write_char(',')
        }
        write_expr_json(sb, args[i])
      }
      sb.write_string("],\"named_args\":[")
      for i in 0..<named_args.length() {
        if i > 0 {
          sb.write_char(',')
        }
        write_named_arg_json(sb, named_args[i])
      }
      sb.write_char(']')
    }
    Func(pos_params, named_params, ret_ty, body) => {
      sb.write_string("\"kind\":\"func\",\"params\":[")
      for i in 0..<pos_params.length() {
        if i > 0 {
          sb.write_char(',')
        }
        write_func_param_json(sb, pos_params[i])
      }
      sb.write_string("],\"named_params\":[")
      for i in 0..<named_params.length() {
        if i > 0 {
          sb.write_char(',')
        }
        write_func_param_json(sb, named_params[i])
      }
      sb.write_string("],\"return_ty\":")
      match ret_ty {
        Some(t) => write_json_string(sb, t)
        None => sb.write_string("null")
      }
      sb.write_string(",\"body\":")
      write_expr_json(sb, body)
    }
    Pipeline(stages) => {
      sb.write_string("\"kind\":\"pipeline\",\"stages\":[")
      for i in 0..<stages.length() {
        if i > 0 {
          sb.write_char(',')
        }
        write_expr_json(sb, stages[i])
      }
      sb.write_char(']')
    }
    Case(branches) => {
      sb.write_string("\"kind\":\"case\",\"branches\":[")
      for i in 0..<branches.length() {
        if i > 0 {
          sb.write_char(',')
        }
        let b = branches[i]
        sb.write_string("{\"condition\":")
        write_expr_json(sb, b.condition)
        sb.write_string(",\"value\":")
        write_expr_json(sb, b.value)
        sb.write_string(",\"span\":")
        write_span_json(sb, b.span)
        sb.write_char('}')
      }
      sb.write_char(']')
    }
    Paren(inner) => {
      sb.write_string("\"kind\":\"paren\",\"expr\":")
      write_expr_json(sb, inner)
    }
  }
  sb.write_string(",\"span\":")
  write_span_json(sb, expr.span)
  sb.write_char('}')
}

///|
fn write_type_expr_json(sb : StringBuilder, ty : TypeExpr) -> Unit {
  sb.write_char('{')
  match ty.kind {
    Named(parts) => {
      sb.write_string("\"kind\":\"named\",\"parts\":[")
      for i in 0..<parts.length() {
        if i > 0 {
          sb.write_char(',')
        }
        write_json_string(sb, parts[i])
      }
      sb.write_char(']')
    }
    Tuple(fields) => {
      sb.write_string("\"kind\":\"tuple\",\"fields\":[")
      for i in 0..<fields.length() {
        if i > 0 {
          sb.write_char(',')
        }
        match fields[i] {
          Single(name_opt, fty) => {
            sb.write_string("{\"kind\":\"single\",\"name\":")
            match name_opt {
              Some(n) => write_json_string(sb, n)
              None => sb.write_string("null")
            }
            sb.write_string(",\"ty\":")
            write_type_expr_json(sb, fty)
            sb.write_char('}')
          }
          Wildcard => sb.write_string("{\"kind\":\"wildcard\"}")
        }
      }
      sb.write_char(']')
    }
    Array(elem_opt) => {
      sb.write_string("\"kind\":\"array\",\"elem\":")
      match elem_opt {
        Some(elem) => write_type_expr_json(sb, elem)
        None => sb.write_string("null")
      }
    }
    Func(params_opt, ret_opt) => {
      sb.write_string("\"kind\":\"func\",\"params\":")
      match params_opt {
        Some(params) => {
          sb.write_char('[')
          for i in 0..<params.length() {
            if i > 0 {
              sb.write_char(',')
            }
            write_type_expr_json(sb, params[i])
          }
          sb.write_char(']')
        }
        None => sb.write_string("null")
      }
      sb.write_string(",\"return_ty\":")
      match ret_opt {
        Some(ret) => write_type_expr_json(sb, ret)
        None => sb.write_string("null")
      }
    }
  }
  sb.write_string(",\"span\":")
  write_span_json(sb, ty.span)
  sb.write_char('}')
}

///|
fn write_stmt_json(sb : StringBuilder, stmt : Stmt) -> Unit {
  sb.write_char('{')
  match stmt.kind {
    PrqlHeader(args) => {
      sb.write_string("\"kind\":\"prql_header\",\"args\":[")
      for i in 0..<args.length() {
        if i > 0 {
          sb.write_char(',')
        }
        write_named_arg_json(sb, args[i])
      }
      sb.write_char(']')
    }
    VarDef(name, value, var_kind) => {
      sb.write_string("\"kind\":\"var_def\",\"var_kind\":")
      let vk = match var_kind {
        Let => "let"
        Into => "into"
      }
      write_json_string(sb, vk)
      sb.write_string(",\"name\":")
      write_json_string(sb, name)
      sb.write_string(",\"value\":")
      write_expr_json(sb, value)
    }
    ModuleDef(name, body) => {
      sb.write_string("\"kind\":\"module_def\",\"name\":")
      write_json_string(sb, name)
      sb.write_string(",\"stmts\":[")
      for i in 0..<body.length() {
        if i > 0 {
          sb.write_char(',')
        }
        write_stmt_json(sb, body[i])
      }
      sb.write_char(']')
    }
    TypeDef(name, ty) => {
      sb.write_string("\"kind\":\"type_def\",\"name\":")
      write_json_string(sb, name)
      sb.write_string(",\"value\":")
      write_type_expr_json(sb, ty)
    }
    Import(alias_opt, path) => {
      sb.write_string("\"kind\":\"import\",\"alias\":")
      match alias_opt {
        Some(a) => write_json_string(sb, a)
        None => sb.write_string("null")
      }
      sb.write_string(",\"path\":[")
      for i in 0..<path.length() {
        if i > 0 {
          sb.write_char(',')
        }
        write_json_string(sb, path[i])
      }
      sb.write_char(']')
    }
    Query(expr) => {
      sb.write_string("\"kind\":\"query\",\"expr\":")
      write_expr_json(sb, expr)
    }
  }
  sb.write_string(",\"annotations\":[")
  for i in 0..<stmt.annotations.length() {
    if i > 0 {
      sb.write_char(',')
    }
    write_annotation_json(sb, stmt.annotations[i])
  }
  sb.write_string("],\"span\":")
  write_span_json(sb, stmt.span)
  sb.write_char('}')
}

///|
/// Serialize a parsed PRQL program AST into deterministic JSON.
pub fn Program::to_json(self : Program) -> String {
  let sb = StringBuilder()
  sb.write_string("{\"kind\":\"program\",\"stmts\":[")
  for i in 0..<self.stmts.length() {
    if i > 0 {
      sb.write_char(',')
    }
    write_stmt_json(sb, self.stmts[i])
  }
  sb.write_string("],\"comments\":[")
  for i in 0..<self.comments.length() {
    if i > 0 {
      sb.write_char(',')
    }
    write_comment_json(sb, self.comments[i])
  }
  sb.write_string("],\"span\":")
  write_span_json(sb, self.span)
  sb.write_char('}')
  sb.to_string()
}

///|
/// Serialize a `SyntaxError` diagnostic into deterministic JSON.
pub fn SyntaxError::to_json(self : SyntaxError) -> String {
  let sb = StringBuilder()
  sb.write_string("{\"code\":")
  write_json_string(sb, self.code.as_str())
  sb.write_string(",\"message\":")
  write_json_string(sb, self.message)
  sb.write_string(",\"span\":")
  write_span_json(sb, self.span)
  sb.write_string(",\"hint\":")
  match self.hint {
    Some(h) => write_json_string(sb, h)
    None => sb.write_string("null")
  }
  sb.write_char('}')
  sb.to_string()
}
