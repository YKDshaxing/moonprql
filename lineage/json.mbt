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
fn write_opt_int_json(sb : StringBuilder, opt : Int32?) -> Unit {
  match opt {
    Some(v) => sb.write_string(v.to_string())
    None => sb.write_string("null")
  }
}

///|
fn write_bool_json(sb : StringBuilder, v : Bool) -> Unit {
  sb.write_string(if v { "true" } else { "false" })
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
fn write_transform_tags_json(
  sb : StringBuilder,
  tags : Array[TransformTag],
) -> Unit {
  sb.write_char('[')
  for i in 0..<tags.length() {
    if i > 0 {
      sb.write_char(',')
    }
    write_json_string(sb, tags[i].as_str())
  }
  sb.write_char(']')
}

///|
fn write_source_ref_json(sb : StringBuilder, src : SourceRef) -> Unit {
  sb.write_string("{\"kind\":")
  write_json_string(sb, src.kind.as_str())
  sb.write_string(",\"table_id\":")
  write_opt_int_json(sb, src.table_id)
  sb.write_string(",\"table_ref_id\":")
  write_opt_int_json(sb, src.table_ref_id)
  sb.write_string(",\"table_path\":")
  write_string_array_json(sb, src.table_path)
  sb.write_string(",\"table_alias\":")
  write_opt_string_json(sb, src.table_alias)
  sb.write_string(",\"column\":")
  write_opt_string_json(sb, src.column)
  sb.write_string(",\"is_wildcard\":")
  write_bool_json(sb, src.is_wildcard)
  sb.write_string(",\"role\":")
  write_json_string(sb, src.role.as_str())
  sb.write_string(",\"qualified_name\":")
  write_json_string(sb, src.qualified_name())
  sb.write_char('}')
}

///|
fn write_source_refs_json(sb : StringBuilder, refs : Array[SourceRef]) -> Unit {
  sb.write_char('[')
  for i in 0..<refs.length() {
    if i > 0 {
      sb.write_char(',')
    }
    write_source_ref_json(sb, refs[i])
  }
  sb.write_char(']')
}

///|
fn write_source_table_json(sb : StringBuilder, tbl : SourceTable) -> Unit {
  sb.write_string("{\"kind\":")
  write_json_string(sb, tbl.kind.as_str())
  sb.write_string(",\"table_id\":")
  write_opt_int_json(sb, tbl.table_id)
  sb.write_string(",\"path\":")
  write_string_array_json(sb, tbl.path)
  sb.write_string(",\"name\":")
  write_opt_string_json(sb, tbl.name)
  sb.write_char('}')
}

///|
fn write_lineage_node_json(sb : StringBuilder, node : LineageNode) -> Unit {
  sb.write_string("{\"id\":")
  sb.write_string(node.id.to_string())
  sb.write_string(",\"kind\":")
  write_json_string(sb, node.kind.as_str())
  sb.write_string(",\"output_index\":")
  write_opt_int_json(sb, node.output_index)
  sb.write_string(",\"cid\":")
  write_opt_int_json(sb, node.cid)
  sb.write_string(",\"table_id\":")
  write_opt_int_json(sb, node.table_id)
  sb.write_string(",\"table_ref_id\":")
  write_opt_int_json(sb, node.table_ref_id)
  sb.write_string(",\"source_kind\":")
  match node.source_kind {
    Some(sk) => write_json_string(sb, sk.as_str())
    None => sb.write_string("null")
  }
  sb.write_string(",\"table_path\":")
  write_string_array_json(sb, node.table_path)
  sb.write_string(",\"table_alias\":")
  write_opt_string_json(sb, node.table_alias)
  sb.write_string(",\"name\":")
  write_opt_string_json(sb, node.name)
  sb.write_string(",\"is_wildcard\":")
  write_bool_json(sb, node.is_wildcard)
  sb.write_char('}')
}

///|
fn write_lineage_edge_json(sb : StringBuilder, edge : LineageEdge) -> Unit {
  sb.write_string("{\"from_node\":")
  sb.write_string(edge.from_node.to_string())
  sb.write_string(",\"to_node\":")
  sb.write_string(edge.to_node.to_string())
  sb.write_string(",\"role\":")
  write_json_string(sb, edge.role.as_str())
  sb.write_string(",\"transforms\":")
  write_transform_tags_json(sb, edge.transforms)
  sb.write_string(",\"via_table_ref_id\":")
  write_opt_int_json(sb, edge.via_table_ref_id)
  sb.write_string(",\"via_table_alias\":")
  write_opt_string_json(sb, edge.via_table_alias)
  sb.write_char('}')
}

///|
fn write_output_column_json(
  sb : StringBuilder,
  col : OutputColumnLineage,
) -> Unit {
  sb.write_string("{\"index\":")
  sb.write_string(col.index.to_string())
  sb.write_string(",\"node_id\":")
  sb.write_string(col.node_id.to_string())
  sb.write_string(",\"cid\":")
  write_opt_int_json(sb, col.cid)
  sb.write_string(",\"name\":")
  write_opt_string_json(sb, col.name)
  sb.write_string(",\"is_wildcard\":")
  write_bool_json(sb, col.is_wildcard)
  sb.write_string(",\"sources\":")
  write_source_refs_json(sb, col.sources)
  sb.write_string(",\"transforms\":")
  write_transform_tags_json(sb, col.transforms)
  sb.write_string(",\"params\":")
  write_string_array_json(sb, col.params)
  sb.write_string(",\"is_opaque\":")
  write_bool_json(sb, col.is_opaque)
  sb.write_string(",\"is_incomplete\":")
  write_bool_json(sb, col.is_incomplete)
  sb.write_string(",\"span\":")
  write_span_json(sb, col.span)
  sb.write_char('}')
}

///|
/// Serialize a `SourceRef` into deterministic JSON.
pub fn SourceRef::to_json(self : SourceRef) -> String {
  let sb = StringBuilder()
  write_source_ref_json(sb, self)
  sb.to_string()
}

///|
/// Serialize an `OutputColumnLineage` summary into deterministic JSON.
pub fn OutputColumnLineage::to_json(self : OutputColumnLineage) -> String {
  let sb = StringBuilder()
  write_output_column_json(sb, self)
  sb.to_string()
}

///|
/// Serialize a complete `QueryLineage` graph and summaries into deterministic JSON.
pub fn QueryLineage::to_json(self : QueryLineage) -> String {
  let sb = StringBuilder()
  sb.write_string("{\"kind\":\"query_lineage\",\"target\":")
  write_opt_string_json(sb, self.target)
  sb.write_string(",\"source_tables\":[")
  for i in 0..<self.source_tables.length() {
    if i > 0 {
      sb.write_char(',')
    }
    write_source_table_json(sb, self.source_tables[i])
  }
  sb.write_string("],\"columns\":[")
  for i in 0..<self.columns.length() {
    if i > 0 {
      sb.write_char(',')
    }
    write_output_column_json(sb, self.columns[i])
  }
  sb.write_string("],\"predicate_sources\":")
  write_source_refs_json(sb, self.predicate_sources)
  sb.write_string(",\"predicate_params\":")
  write_string_array_json(sb, self.predicate_params)
  sb.write_string(",\"has_opaque_predicate\":")
  write_bool_json(sb, self.has_opaque_predicate)
  sb.write_string(",\"is_incomplete\":")
  write_bool_json(sb, self.is_incomplete)
  sb.write_string(",\"nodes\":[")
  for i in 0..<self.nodes.length() {
    if i > 0 {
      sb.write_char(',')
    }
    write_lineage_node_json(sb, self.nodes[i])
  }
  sb.write_string("],\"edges\":[")
  for i in 0..<self.edges.length() {
    if i > 0 {
      sb.write_char(',')
    }
    write_lineage_edge_json(sb, self.edges[i])
  }
  sb.write_string("]}")
  sb.to_string()
}
