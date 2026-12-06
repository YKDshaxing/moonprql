///|
/// Classification of a transformation step encountered along a column's lineage path.
#derive(Eq, Debug)
pub(all) enum TransformTag {
  Derived
  Aggregated
  Windowed
  Joined
  SetOp
  Looped
  SStringOpaque
}

///|
/// Lowercase canonical string name for `TransformTag`.
pub fn TransformTag::as_str(self : TransformTag) -> String {
  match self {
    Derived => "derived"
    Aggregated => "aggregated"
    Windowed => "windowed"
    Joined => "joined"
    SetOp => "set_op"
    Looped => "looped"
    SStringOpaque => "s_string_opaque"
  }
}

///|
/// Kind of terminal data source reached by column lineage backtracking.
#derive(Eq, Debug)
pub(all) enum SourceKind {
  ExternTable
  InlineLiteral
  SStringRelation
}

///|
/// Lowercase canonical string name for `SourceKind`.
pub fn SourceKind::as_str(self : SourceKind) -> String {
  match self {
    ExternTable => "extern_table"
    InlineLiteral => "inline_literal"
    SStringRelation => "s_string_relation"
  }
}

///|
/// Role played by an upstream source column or relation dependency.
#derive(Eq, Debug)
pub(all) enum DependencyRole {
  Direct
  WindowContext
  RelationLevel
  Predicate
}

///|
/// Lowercase canonical string name for `DependencyRole`.
pub fn DependencyRole::as_str(self : DependencyRole) -> String {
  match self {
    Direct => "direct"
    WindowContext => "window_context"
    RelationLevel => "relation_level"
    Predicate => "predicate"
  }
}

///|
/// Kind of node in the shared column and relation lineage dependency graph.
#derive(Eq, Debug)
pub(all) enum LineageNodeKind {
  OutputColumn
  Column
  SourceColumn
  RelationInput
}

///|
/// Lowercase canonical string name for `LineageNodeKind`.
pub fn LineageNodeKind::as_str(self : LineageNodeKind) -> String {
  match self {
    OutputColumn => "output_column"
    Column => "column"
    SourceColumn => "source_column"
    RelationInput => "relation_input"
  }
}

///|
/// Terminal upstream source column (or relation wildcard) referenced by an output
/// column or query-level predicate clause.
/// `table_id` and `table_ref_id` are `None` for direct non-pipeline root relations
/// that do not pass through a `TableDecl`/`TableRef`.
#derive(Eq, Debug)
pub(all) struct SourceRef {
  kind : SourceKind
  table_id : Int32?
  table_ref_id : Int32?
  table_path : Array[String]
  table_alias : String?
  column : String?
  is_wildcard : Bool
  role : DependencyRole
}

///|
/// Render a human-readable qualified column display string such as
/// `db.employees.salary`, `employees.*`, `<inline>.x`, or `<s_string>.*`.
pub fn SourceRef::qualified_name(self : SourceRef) -> String {
  let table_label = match self.kind {
    ExternTable =>
      if !self.table_path.is_empty() {
        join_dot_path(self.table_path)
      } else {
        match self.table_alias {
          Some(a) => a
          None => "<extern>"
        }
      }
    InlineLiteral =>
      match self.table_alias {
        Some(a) => a
        None => "<inline>"
      }
    SStringRelation =>
      match self.table_alias {
        Some(a) => a
        None => "<s_string>"
      }
  }
  let col_label = if self.is_wildcard {
    "*"
  } else {
    match self.column {
      Some(c) if !c.is_empty() => c
      _ => "<anonymous>"
    }
  }
  "\{table_label}.\{col_label}"
}

///|
/// Reachable leaf table summary collected across the query.
#derive(Eq, Debug)
pub(all) struct SourceTable {
  kind : SourceKind
  table_id : Int32?
  path : Array[String]
  name : String?
}

///|
/// Shared node in `QueryLineage.nodes`, addressed by sequential integer `id`.
#derive(Eq, Debug)
pub(all) struct LineageNode {
  id : Int32
  kind : LineageNodeKind
  output_index : Int32?
  cid : Int32?
  table_id : Int32?
  table_ref_id : Int32?
  source_kind : SourceKind?
  table_path : Array[String]
  table_alias : String?
  name : String?
  is_wildcard : Bool
}

///|
/// Directed dependency edge (`from_node` depends on `to_node`, downstream -> upstream)
/// preserving CTE/table reference instantiation (`via_table_ref_id` / `via_table_alias`),
/// dependency role, and transforms applied across that step.
#derive(Eq, Debug)
pub(all) struct LineageEdge {
  from_node : Int32
  to_node : Int32
  role : DependencyRole
  transforms : Array[TransformTag]
  via_table_ref_id : Int32?
  via_table_alias : String?
}

///|
/// Summary lineage record for a single root query output column slot.
#derive(Eq, Debug)
pub(all) struct OutputColumnLineage {
  index : Int32
  node_id : Int32
  cid : Int32?
  name : String?
  is_wildcard : Bool
  sources : Array[SourceRef]
  transforms : Array[TransformTag]
  params : Array[String]
  is_opaque : Bool
  is_incomplete : Bool
  span : @syntax.Span
}

///|
/// Complete output column lineage graph and query-level summaries for an `@rq.Query`.
#derive(Eq, Debug)
pub(all) struct QueryLineage {
  target : String?
  source_tables : Array[SourceTable]
  columns : Array[OutputColumnLineage]
  predicate_sources : Array[SourceRef]
  predicate_params : Array[String]
  has_opaque_predicate : Bool
  is_incomplete : Bool
  nodes : Array[LineageNode]
  edges : Array[LineageEdge]
}

///|
/// Look up an output column by its 0-based output slot index.
pub fn QueryLineage::column_at(
  self : QueryLineage,
  index : Int32,
) -> OutputColumnLineage? {
  if index >= 0 && index < self.columns.length() {
    Some(self.columns[index])
  } else {
    None
  }
}

///|
/// Look up an output column by name, returning `Some(col)` ONLY when the name
/// matches uniquely. Returns `None` when no output column matches or when
/// multiple output columns share the same name (use `columns_by_name` or
/// `column_at` in that case).
pub fn QueryLineage::column_by_name(
  self : QueryLineage,
  name : String,
) -> OutputColumnLineage? {
  let mut found : OutputColumnLineage? = None
  for col in self.columns {
    match col.name {
      Some(n) if n == name =>
        match found {
          None => found = Some(col)
          Some(_) => return None
        }
      _ => ()
    }
  }
  found
}

///|
/// Return all output columns matching `name`, preserving output slot order.
pub fn QueryLineage::columns_by_name(
  self : QueryLineage,
  name : String,
) -> Array[OutputColumnLineage] {
  let out : Array[OutputColumnLineage] = []
  for col in self.columns {
    match col.name {
      Some(n) if n == name => out.push(col)
      _ => ()
    }
  }
  out
}

///|
fn join_dot_path(parts : Array[String]) -> String {
  let sb = StringBuilder()
  for i in 0..<parts.length() {
    if i > 0 {
      sb.write_char('.')
    }
    sb.write_string(parts[i])
  }
  sb.to_string()
}
