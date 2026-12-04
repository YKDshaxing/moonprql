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
fn write_opt_string_json(sb : StringBuilder, opt : String?) -> Unit {
  match opt {
    Some(s) => write_json_string(sb, s)
    None => sb.write_string("null")
  }
}

///|
fn write_span_json(sb : StringBuilder, span : @syntax.Span) -> Unit {
  sb.write_string("{\"start\":")
  sb.write_string(span.start.to_string())
  sb.write_string(",\"end\":")
  sb.write_string(span.end.to_string())
  sb.write_char('}')
}

///|
fn write_int_array_json(sb : StringBuilder, items : Array[Int32]) -> Unit {
  sb.write_char('[')
  for i in 0..<items.length() {
    if i > 0 {
      sb.write_char(',')
    }
    sb.write_string(items[i].to_string())
  }
  sb.write_char(']')
}

///|
fn write_string_array_json(sb : StringBuilder, items : Array[String]) -> Unit {
  sb.write_char('[')
  for i in 0..<items.length() {
    if i > 0 {
      sb.write_char(',')
    }
    write_json_string(sb, items[i])
  }
  sb.write_char(']')
}

///|
fn write_literal_fields_json(sb : StringBuilder, lit : @syntax.Literal) -> Unit {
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

///|
fn write_interp_parts_json(
  sb : StringBuilder,
  parts : Array[InterpolatePart],
) -> Unit {
  sb.write_char('[')
  for i in 0..<parts.length() {
    if i > 0 {
      sb.write_char(',')
    }
    match parts[i] {
      Literal(s) => {
        sb.write_string("{\"kind\":\"literal\",\"value\":")
        write_json_string(sb, s)
        sb.write_char('}')
      }
      Expr(expr, fmt_spec) => {
        sb.write_string("{\"kind\":\"expr\",\"expr\":")
        write_expr_json(sb, expr)
        sb.write_string(",\"format\":")
        write_opt_string_json(sb, fmt_spec)
        sb.write_char('}')
      }
    }
  }
  sb.write_char(']')
}

///|
fn write_opt_expr_json(sb : StringBuilder, opt : Expr?) -> Unit {
  match opt {
    Some(expr) => write_expr_json(sb, expr)
    None => sb.write_string("null")
  }
}

///|
fn write_expr_array_json(sb : StringBuilder, items : Array[Expr]) -> Unit {
  sb.write_char('[')
  for i in 0..<items.length() {
    if i > 0 {
      sb.write_char(',')
    }
    write_expr_json(sb, items[i])
  }
  sb.write_char(']')
}

///|
fn write_expr_json(sb : StringBuilder, expr : Expr) -> Unit {
  sb.write_char('{')
  match expr.kind {
    ColumnRef(cid) => {
      sb.write_string("\"kind\":\"column_ref\",\"id\":")
      sb.write_string(cid.to_string())
    }
    Literal(lit) => {
      sb.write_string("\"kind\":\"literal\",")
      write_literal_fields_json(sb, lit)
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
    BuiltinCall(name, args) => {
      sb.write_string("\"kind\":\"builtin_call\",\"name\":")
      write_json_string(sb, name)
      sb.write_string(",\"args\":")
      write_expr_array_json(sb, args)
    }
    Cast(inner, ty) => {
      sb.write_string("\"kind\":\"cast\",\"expr\":")
      write_expr_json(sb, inner)
      sb.write_string(",\"ty\":")
      write_json_string(sb, ty)
    }
    Case(branches, otherwise) => {
      sb.write_string("\"kind\":\"case\",\"branches\":[")
      for i in 0..<branches.length() {
        if i > 0 {
          sb.write_char(',')
        }
        let (cond, value) = branches[i]
        sb.write_string("{\"condition\":")
        write_expr_json(sb, cond)
        sb.write_string(",\"value\":")
        write_expr_json(sb, value)
        sb.write_char('}')
      }
      sb.write_string("],\"otherwise\":")
      write_opt_expr_json(sb, otherwise)
    }
    SString(parts) => {
      sb.write_string("\"kind\":\"s_string\",\"parts\":")
      write_interp_parts_json(sb, parts)
    }
    FString(parts) => {
      sb.write_string("\"kind\":\"f_string\",\"parts\":")
      write_interp_parts_json(sb, parts)
    }
    Array(items) => {
      sb.write_string("\"kind\":\"array\",\"items\":")
      write_expr_array_json(sb, items)
    }
    Range(start, end) => {
      sb.write_string("\"kind\":\"range\",\"start\":")
      write_opt_expr_json(sb, start)
      sb.write_string(",\"end\":")
      write_opt_expr_json(sb, end)
    }
    Param(name) => {
      sb.write_string("\"kind\":\"param\",\"name\":")
      write_json_string(sb, name)
    }
  }
  sb.write_string(",\"span\":")
  write_span_json(sb, expr.span)
  sb.write_char('}')
}

///|
fn write_column_sorts_json(
  sb : StringBuilder,
  sorts : Array[ColumnSort],
) -> Unit {
  sb.write_char('[')
  for i in 0..<sorts.length() {
    if i > 0 {
      sb.write_char(',')
    }
    let s = sorts[i]
    sb.write_string("{\"direction\":")
    write_json_string(sb, s.direction.as_str())
    sb.write_string(",\"column\":")
    sb.write_string(s.column.to_string())
    sb.write_char('}')
  }
  sb.write_char(']')
}

///|
fn write_window_frame_json(sb : StringBuilder, frame : WindowFrame) -> Unit {
  sb.write_string("{\"kind\":")
  write_json_string(sb, frame.kind.as_str())
  sb.write_string(",\"start\":")
  write_opt_expr_json(sb, frame.start)
  sb.write_string(",\"end\":")
  write_opt_expr_json(sb, frame.end)
  sb.write_char('}')
}

///|
fn write_window_json(sb : StringBuilder, win : Window) -> Unit {
  sb.write_string("{\"frame\":")
  match win.frame {
    Some(f) => write_window_frame_json(sb, f)
    None => sb.write_string("null")
  }
  sb.write_string(",\"partition\":")
  write_int_array_json(sb, win.partition)
  sb.write_string(",\"sort\":")
  write_column_sorts_json(sb, win.sort)
  sb.write_char('}')
}

///|
fn write_take_json(sb : StringBuilder, take : Take) -> Unit {
  sb.write_string("{\"range_start\":")
  write_opt_expr_json(sb, take.range_start)
  sb.write_string(",\"range_end\":")
  write_opt_expr_json(sb, take.range_end)
  sb.write_string(",\"partition\":")
  write_int_array_json(sb, take.partition)
  sb.write_string(",\"sort\":")
  write_column_sorts_json(sb, take.sort)
  sb.write_char('}')
}

///|
fn write_compute_json(sb : StringBuilder, comp : Compute) -> Unit {
  sb.write_string("{\"id\":")
  sb.write_string(comp.id.to_string())
  sb.write_string(",\"expr\":")
  write_expr_json(sb, comp.expr)
  sb.write_string(",\"window\":")
  match comp.window {
    Some(w) => write_window_json(sb, w)
    None => sb.write_string("null")
  }
  sb.write_string(",\"is_aggregation\":")
  sb.write_string(if comp.is_aggregation { "true" } else { "false" })
  sb.write_string(",\"name\":")
  write_opt_string_json(sb, comp.name)
  sb.write_string(",\"span\":")
  write_span_json(sb, comp.span)
  sb.write_char('}')
}

///|
fn write_relation_column_json(sb : StringBuilder, col : RelationColumn) -> Unit {
  match col {
    Single(name) => {
      sb.write_string("{\"kind\":\"single\",\"name\":")
      write_opt_string_json(sb, name)
      sb.write_char('}')
    }
    Wildcard => sb.write_string("{\"kind\":\"wildcard\"}")
  }
}

///|
fn write_table_ref_json(sb : StringBuilder, tref : TableRef) -> Unit {
  sb.write_string("{\"id\":")
  sb.write_string(tref.id.to_string())
  sb.write_string(",\"source\":")
  sb.write_string(tref.source.to_string())
  sb.write_string(",\"columns\":[")
  for i in 0..<tref.columns.length() {
    if i > 0 {
      sb.write_char(',')
    }
    let (col, cid) = tref.columns[i]
    sb.write_string("{\"column\":")
    write_relation_column_json(sb, col)
    sb.write_string(",\"cid\":")
    sb.write_string(cid.to_string())
    sb.write_char('}')
  }
  sb.write_string("],\"name\":")
  write_opt_string_json(sb, tref.name)
  sb.write_char('}')
}

///|
fn write_transform_json(sb : StringBuilder, tr : Transform) -> Unit {
  sb.write_char('{')
  match tr {
    From(tref) => {
      sb.write_string("\"kind\":\"from\",\"table\":")
      write_table_ref_json(sb, tref)
    }
    Compute(comp) => {
      sb.write_string("\"kind\":\"compute\",\"compute\":")
      write_compute_json(sb, comp)
    }
    Select(cids) => {
      sb.write_string("\"kind\":\"select\",\"columns\":")
      write_int_array_json(sb, cids)
    }
    Filter(expr) => {
      sb.write_string("\"kind\":\"filter\",\"expr\":")
      write_expr_json(sb, expr)
    }
    Aggregate(partition, compute) => {
      sb.write_string("\"kind\":\"aggregate\",\"partition\":")
      write_int_array_json(sb, partition)
      sb.write_string(",\"compute\":")
      write_int_array_json(sb, compute)
    }
    Sort(sorts) => {
      sb.write_string("\"kind\":\"sort\",\"columns\":")
      write_column_sorts_json(sb, sorts)
    }
    Take(take) => {
      sb.write_string("\"kind\":\"take\",\"take\":")
      write_take_json(sb, take)
    }
    Join(side, with_ref, filter, span) => {
      sb.write_string("\"kind\":\"join\",\"side\":")
      write_json_string(sb, side.as_str())
      sb.write_string(",\"with\":")
      write_table_ref_json(sb, with_ref)
      sb.write_string(",\"filter\":")
      write_expr_json(sb, filter)
      sb.write_string(",\"span\":")
      write_span_json(sb, span)
    }
    SetOp(op, bottom, col_map, span) => {
      sb.write_string("\"kind\":\"set_op\",\"op\":")
      write_json_string(sb, op.as_str())
      sb.write_string(",\"bottom\":")
      write_table_ref_json(sb, bottom)
      sb.write_string(",\"columns\":[")
      for i in 0..<col_map.length() {
        if i > 0 {
          sb.write_char(',')
        }
        let (out_cid, left_cid, right_cid) = col_map[i]
        sb.write_string("{\"out\":")
        sb.write_string(out_cid.to_string())
        sb.write_string(",\"left\":")
        sb.write_string(left_cid.to_string())
        sb.write_string(",\"right\":")
        sb.write_string(right_cid.to_string())
        sb.write_char('}')
      }
      sb.write_string("],\"span\":")
      write_span_json(sb, span)
    }
  }
  sb.write_char('}')
}

///|
fn write_transforms_json(
  sb : StringBuilder,
  transforms : Array[Transform],
) -> Unit {
  sb.write_char('[')
  for i in 0..<transforms.length() {
    if i > 0 {
      sb.write_char(',')
    }
    write_transform_json(sb, transforms[i])
  }
  sb.write_char(']')
}

///|
fn write_relation_json(sb : StringBuilder, rel : Relation) -> Unit {
  sb.write_char('{')
  match rel.kind {
    ExternRef(path) => {
      sb.write_string("\"kind\":\"extern_ref\",\"path\":")
      write_string_array_json(sb, path)
    }
    Literal(col_names, rows) => {
      sb.write_string("\"kind\":\"literal\",\"column_names\":")
      write_string_array_json(sb, col_names)
      sb.write_string(",\"rows\":[")
      for i in 0..<rows.length() {
        if i > 0 {
          sb.write_char(',')
        }
        write_expr_array_json(sb, rows[i])
      }
      sb.write_char(']')
    }
    SString(parts) => {
      sb.write_string("\"kind\":\"s_string\",\"parts\":")
      write_interp_parts_json(sb, parts)
    }
    Pipeline(transforms) => {
      sb.write_string("\"kind\":\"pipeline\",\"transforms\":")
      write_transforms_json(sb, transforms)
    }
    Loop(initial, self_ref, step) => {
      sb.write_string("\"kind\":\"loop\",\"initial\":")
      write_table_ref_json(sb, initial)
      sb.write_string(",\"self_ref\":")
      write_table_ref_json(sb, self_ref)
      sb.write_string(",\"step\":")
      write_transforms_json(sb, step)
    }
  }
  sb.write_string(",\"columns\":[")
  for i in 0..<rel.columns.length() {
    if i > 0 {
      sb.write_char(',')
    }
    write_relation_column_json(sb, rel.columns[i])
  }
  sb.write_string("],\"span\":")
  write_span_json(sb, rel.span)
  sb.write_char('}')
}

///|
fn write_table_decl_json(sb : StringBuilder, decl : TableDecl) -> Unit {
  sb.write_string("{\"id\":")
  sb.write_string(decl.id.to_string())
  sb.write_string(",\"name\":")
  write_opt_string_json(sb, decl.name)
  sb.write_string(",\"relation\":")
  write_relation_json(sb, decl.relation)
  sb.write_string(",\"prefer_cte\":")
  sb.write_string(if decl.prefer_cte { "true" } else { "false" })
  sb.write_char('}')
}

///|
fn write_column_origin_json(sb : StringBuilder, origin : ColumnOrigin) -> Unit {
  match origin {
    TableColumn(table_id, table_ref_id, column) => {
      sb.write_string("{\"kind\":\"table_column\",\"table_id\":")
      sb.write_string(table_id.to_string())
      sb.write_string(",\"table_ref_id\":")
      sb.write_string(table_ref_id.to_string())
      sb.write_string(",\"column\":")
      write_json_string(sb, column)
      sb.write_char('}')
    }
    TableWildcard(table_id, table_ref_id) => {
      sb.write_string("{\"kind\":\"table_wildcard\",\"table_id\":")
      sb.write_string(table_id.to_string())
      sb.write_string(",\"table_ref_id\":")
      sb.write_string(table_ref_id.to_string())
      sb.write_char('}')
    }
    Computed(expr, compute_kind) => {
      sb.write_string("{\"kind\":\"computed\",\"expr\":")
      write_expr_json(sb, expr)
      sb.write_string(",\"compute_kind\":")
      write_json_string(sb, compute_kind.as_str())
      sb.write_char('}')
    }
    SetOp(op, left_cid, right_cid) => {
      sb.write_string("{\"kind\":\"set_op\",\"op\":")
      write_json_string(sb, op.as_str())
      sb.write_string(",\"left\":")
      sb.write_string(left_cid.to_string())
      sb.write_string(",\"right\":")
      sb.write_string(right_cid.to_string())
      sb.write_char('}')
    }
    LoopCol(initial_cid, step_cid) => {
      sb.write_string("{\"kind\":\"loop_col\",\"initial\":")
      sb.write_string(initial_cid.to_string())
      sb.write_string(",\"step\":")
      sb.write_string(step_cid.to_string())
      sb.write_char('}')
    }
  }
}

///|
fn write_column_meta_json(sb : StringBuilder, meta : ColumnMeta) -> Unit {
  sb.write_string("{\"id\":")
  sb.write_string(meta.id.to_string())
  sb.write_string(",\"name\":")
  write_opt_string_json(sb, meta.name)
  sb.write_string(",\"origin\":")
  write_column_origin_json(sb, meta.origin)
  sb.write_string(",\"span\":")
  write_span_json(sb, meta.span)
  sb.write_char('}')
}

///|
fn write_query_def_json(sb : StringBuilder, def : QueryDef) -> Unit {
  sb.write_string("{\"version\":")
  write_opt_string_json(sb, def.version)
  sb.write_string(",\"target\":")
  write_opt_string_json(sb, def.target)
  sb.write_string(",\"other\":[")
  for i in 0..<def.other.length() {
    if i > 0 {
      sb.write_char(',')
    }
    let (k, v) = def.other[i]
    sb.write_string("{\"key\":")
    write_json_string(sb, k)
    sb.write_string(",\"value\":")
    write_json_string(sb, v)
    sb.write_char('}')
  }
  sb.write_string("]}")
}

///|
/// Serialize a `CompileLimits` value into deterministic JSON.
pub fn CompileLimits::to_json(self : CompileLimits) -> String {
  let sb = StringBuilder()
  sb.write_string("{\"parse\":{\"max_source_bytes\":")
  sb.write_string(self.parse.max_source_bytes.to_string())
  sb.write_string(",\"max_tokens\":")
  sb.write_string(self.parse.max_tokens.to_string())
  sb.write_string(",\"max_ast_nodes\":")
  sb.write_string(self.parse.max_ast_nodes.to_string())
  sb.write_string(",\"max_parse_depth\":")
  sb.write_string(self.parse.max_parse_depth.to_string())
  sb.write_string("},\"max_call_depth\":")
  sb.write_string(self.max_call_depth.to_string())
  sb.write_string(",\"max_expansion_steps\":")
  sb.write_string(self.max_expansion_steps.to_string())
  sb.write_string(",\"max_cte_count\":")
  sb.write_string(self.max_cte_count.to_string())
  sb.write_string(",\"max_output_bytes\":")
  sb.write_string(self.max_output_bytes.to_string())
  sb.write_char('}')
  sb.to_string()
}

///|
/// Serialize an RQ `Expr` into deterministic JSON.
pub fn Expr::to_json(self : Expr) -> String {
  let sb = StringBuilder()
  write_expr_json(sb, self)
  sb.to_string()
}

///|
/// Serialize a resolved RQ `Query` into deterministic JSON.
pub fn Query::to_json(self : Query) -> String {
  let sb = StringBuilder()
  sb.write_string("{\"kind\":\"query\",\"def\":")
  write_query_def_json(sb, self.def)
  sb.write_string(",\"tables\":[")
  for i in 0..<self.tables.length() {
    if i > 0 {
      sb.write_char(',')
    }
    write_table_decl_json(sb, self.tables[i])
  }
  sb.write_string("],\"columns\":[")
  for i in 0..<self.columns.length() {
    if i > 0 {
      sb.write_char(',')
    }
    write_column_meta_json(sb, self.columns[i])
  }
  sb.write_string("],\"relation\":")
  write_relation_json(sb, self.relation)
  sb.write_char('}')
  sb.to_string()
}
