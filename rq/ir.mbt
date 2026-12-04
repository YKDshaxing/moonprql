///|
/// Query-level metadata parsed from the `prql` header directive.
#derive(Eq, Debug)
pub(all) struct QueryDef {
  version : String?
  target : String?
  other : Array[(String, String)]
}

///|
/// Construct an empty `QueryDef` with no version, target, or extra options.
pub fn QueryDef::empty() -> QueryDef {
  { version: None, target: None, other: [], }
}

///|
/// Prefix unary operators retained in RQ expressions (`EqSelf` is expanded
/// during semantic resolution and never reaches RQ).
#derive(Eq, Debug)
pub(all) enum UnaryOp {
  Neg
  Pos
  Not
}

///|
/// Canonical operator symbol for an RQ `UnaryOp`.
pub fn UnaryOp::symbol(self : UnaryOp) -> String {
  match self {
    Neg => "-"
    Pos => "+"
    Not => "!"
  }
}

///|
/// Ordering direction for `sort`, `window`, and `take` specifications.
#derive(Eq, Debug)
pub(all) enum SortDirection {
  Asc
  Desc
}

///|
/// Lowercase canonical string name for `SortDirection`.
pub fn SortDirection::as_str(self : SortDirection) -> String {
  match self {
    Asc => "asc"
    Desc => "desc"
  }
}

///|
/// Ordering clause referencing a resolved column ID (`cid`) and direction.
#derive(Eq, Debug)
pub(all) struct ColumnSort {
  direction : SortDirection
  column : Int32
}

///|
/// SQL join side for `Transform::Join`.
#derive(Eq, Debug)
pub(all) enum JoinSide {
  Inner
  Left
  Right
  Full
}

///|
/// Lowercase canonical string name for `JoinSide`.
pub fn JoinSide::as_str(self : JoinSide) -> String {
  match self {
    Inner => "inner"
    Left => "left"
    Right => "right"
    Full => "full"
  }
}

///|
/// Relational set operation kind (`append` = `UNION ALL`, `remove` = `EXCEPT`,
/// `intersect` = `INTERSECT`).
#derive(Eq, Debug)
pub(all) enum SetOpKind {
  Append
  Remove
  Intersect
}

///|
/// Lowercase canonical string name for `SetOpKind`.
pub fn SetOpKind::as_str(self : SetOpKind) -> String {
  match self {
    Append => "append"
    Remove => "remove"
    Intersect => "intersect"
  }
}

///|
/// SQL window frame unit (`ROWS` vs `RANGE`).
#derive(Eq, Debug)
pub(all) enum WindowKind {
  Rows
  Range
}

///|
/// Lowercase canonical string name for `WindowKind`.
pub fn WindowKind::as_str(self : WindowKind) -> String {
  match self {
    Rows => "rows"
    Range => "range"
  }
}

///|
/// Window frame specification; `None` for `start` or `end` denotes `UNBOUNDED`.
#derive(Eq, Debug)
pub(all) struct WindowFrame {
  kind : WindowKind
  start : Expr?
  end : Expr?
}

///|
/// Window clause attached to an atomic windowed `Compute`.
/// `frame` is `None` for non-frameable functions such as `row_number`, `rank`,
/// `rank_dense`, `lag`, and `lead`.
#derive(Eq, Debug)
pub(all) struct Window {
  frame : WindowFrame?
  partition : Array[Int32]
  sort : Array[ColumnSort]
}

///|
/// Row-slicing specification for `Transform::Take`.
/// `range_start` and `range_end` are 1-based inclusive bounds (`None` = open).
#derive(Eq, Debug)
pub(all) struct Take {
  range_start : Expr?
  range_end : Expr?
  partition : Array[Int32]
  sort : Array[ColumnSort]
}

///|
/// Segment of a resolved `f"..."` or `s"..."` interpolated expression.
#derive(Eq, Debug)
pub(all) enum InterpolatePart {
  Literal(String)
  Expr(Expr, String?)
}

///|
/// Resolved RQ scalar or opaque expression with source UTF-8 byte span.
#derive(Eq, Debug)
pub(all) struct Expr {
  kind : ExprKind
  span : @syntax.Span
}

///|
/// Expression kinds in the database-independent RQ IR.
#derive(Eq, Debug)
pub(all) enum ExprKind {
  ColumnRef(Int32)
  Literal(@syntax.Literal)
  Unary(UnaryOp, Expr)
  Binary(@syntax.BinaryOp, Expr, Expr)
  BuiltinCall(String, Array[Expr])
  Cast(Expr, String)
  Case(Array[(Expr, Expr)], Expr?)
  SString(Array[InterpolatePart])
  FString(Array[InterpolatePart])
  Array(Array[Expr])
  Range(Expr?, Expr?)
  Param(String)
}

///|
/// Computed column definition bound to a globally unique `cid`.
/// Invariant: when `window` is `Some(_)`, `expr` contains a single atomic
/// window or aggregate call so downstream SQL anchor splitting is unambiguous.
#derive(Eq, Debug)
pub(all) struct Compute {
  id : Int32
  expr : Expr
  window : Window?
  is_aggregation : Bool
  name : String?
  span : @syntax.Span
}

///|
/// Column slot shape exposed by a `Relation` or `TableRef`.
#derive(Eq, Debug)
pub(all) enum RelationColumn {
  Single(String?)
  Wildcard
}

///|
/// Instantiated reference to a `TableDecl` (`source`) with a globally unique
/// instance `id` (disambiguating self-joins) and its bound `(RelationColumn, cid)` pairs.
#derive(Eq, Debug)
pub(all) struct TableRef {
  id : Int32
  source : Int32
  columns : Array[(RelationColumn, Int32)]
  name : String?
}

///|
/// Relational pipeline transform step.
/// - `Aggregate(partition, compute)`: grouped column IDs and aggregate compute IDs.
/// - `Join(side, with_ref, filter, span)`: relational join against `with_ref`.
/// - `SetOp(kind, bottom, column_map, span)`: `column_map` holds `(out_cid, left_cid, right_cid)` triples.
#derive(Eq, Debug)
pub(all) enum Transform {
  From(TableRef)
  Compute(Compute)
  Select(Array[Int32])
  Filter(Expr)
  Aggregate(Array[Int32], Array[Int32])
  Sort(Array[ColumnSort])
  Take(Take)
  Join(JoinSide, TableRef, Expr, @syntax.Span)
  SetOp(SetOpKind, TableRef, Array[(Int32, Int32, Int32)], @syntax.Span)
}

///|
/// Concrete body of a `Relation`.
/// - `Pipeline(transforms)`: invariant requires ending with `Transform::Select`
///   matching `Relation.columns` 1-to-1.
/// - `Loop(initial, self_ref, step)`: recursive CTE with initial input, self
///   reference targeting the enclosing `TableDecl.id`, and step pipeline.
#derive(Eq, Debug)
pub(all) enum RelationKind {
  ExternRef(Array[String])
  Literal(Array[String], Array[Array[Expr]])
  SString(Array[InterpolatePart])
  Pipeline(Array[Transform])
  Loop(TableRef, TableRef, Array[Transform])
}

///|
/// Relation node pairing its `RelationKind` with its output column schema.
#derive(Eq, Debug)
pub(all) struct Relation {
  kind : RelationKind
  columns : Array[RelationColumn]
  span : @syntax.Span
}

///|
/// Table or CTE declaration referenced by `TableRef.source`.
#derive(Eq, Debug)
pub(all) struct TableDecl {
  id : Int32
  name : String?
  relation : Relation
  prefer_cte : Bool
}

///|
/// Classification of a `ColumnOrigin::Computed` column for lineage analysis.
#derive(Eq, Debug)
pub(all) enum ComputeKind {
  Derived
  Aggregated
  Windowed
}

///|
/// Lowercase canonical string name for `ComputeKind`.
pub fn ComputeKind::as_str(self : ComputeKind) -> String {
  match self {
    Derived => "derived"
    Aggregated => "aggregated"
    Windowed => "windowed"
  }
}

///|
/// Provenance origin of a column ID (`cid`) recorded in `Query.columns`.
/// - `TableColumn(table_id, table_ref_id, column)`
/// - `TableWildcard(table_id, table_ref_id)`
/// - `Computed(expr, compute_kind)`
/// - `SetOp(kind, left_cid, right_cid)`
/// - `LoopCol(initial_cid, step_cid)`
#derive(Eq, Debug)
pub(all) enum ColumnOrigin {
  TableColumn(Int32, Int32, String)
  TableWildcard(Int32, Int32)
  Computed(Expr, ComputeKind)
  SetOp(SetOpKind, Int32, Int32)
  LoopCol(Int32, Int32)
}

///|
/// Metadata and lineage origin for a globally unique column ID (`cid`).
#derive(Eq, Debug)
pub(all) struct ColumnMeta {
  id : Int32
  name : String?
  origin : ColumnOrigin
  span : @syntax.Span
}

///|
/// Complete resolved Relational Query (RQ) IR.
/// Invariant: `columns` is indexed sequentially by `cid = 0..columns.length()-1`.
#derive(Eq, Debug)
pub(all) struct Query {
  def : QueryDef
  tables : Array[TableDecl]
  columns : Array[ColumnMeta]
  relation : Relation
}

///|
/// Look up `ColumnMeta` by column ID (`cid`), using an O(1) fast path when
/// `columns` is sequentially indexed and falling back to linear search.
pub fn Query::column_meta(self : Query, cid : Int32) -> ColumnMeta? {
  if cid >= 0 && cid < self.columns.length() && self.columns[cid].id == cid {
    return Some(self.columns[cid])
  }
  for col in self.columns {
    if col.id == cid {
      return Some(col)
    }
  }
  None
}

///|
/// Look up `TableDecl` by table ID (`tid`), using an O(1) fast path when
/// `tables` is sequentially indexed and falling back to linear search.
pub fn Query::table_decl(self : Query, tid : Int32) -> TableDecl? {
  if tid >= 0 && tid < self.tables.length() && self.tables[tid].id == tid {
    return Some(self.tables[tid])
  }
  for tbl in self.tables {
    if tbl.id == tid {
      return Some(tbl)
    }
  }
  None
}
