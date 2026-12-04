///|
/// A single item in a planned SQL `SELECT` projection list.
priv enum SqlSelectItem {
  Wildcard
  /// `(rendered_expr_sql, optional_quoted_alias)`
  Expr(String, String?)
}

///|
/// A single item in a planned SQL `ORDER BY` clause.
priv struct SqlOrderItem {
  sql : String
  direction : @rq.SortDirection
}

///|
/// A planned single-layer SQL `SELECT` statement.
priv struct SqlSelect {
  items : Array[SqlSelectItem]
  from : String?
  wheres : Array[String]
  order_by : Array[SqlOrderItem]
  limit : String?
}

///|
/// Body of a CTE or top-level query.
priv enum SqlBody {
  Select(SqlSelect)
  UnionAll(Array[SqlSelect])
  RawSql(String)
}

///|
/// A planned CTE definition (`<name> AS (<body>)`).
priv struct SqlCte {
  name : String
  body : SqlBody
}

///|
/// Complete Anchor-split SQL compilation plan (CTEs in topological order + main query).
priv struct SqlPlan {
  ctes : Array[SqlCte]
  main : SqlBody
}

///|
/// Metadata recorded per positional `Single` output slot of a materialized `TableDecl` CTE.
priv struct CtePosCol {
  phys_name : String
  projected_with_wildcard_same_name : Bool
}

///|
/// Cached materialization metadata for a `TableDecl`.
priv struct MaterializedTable {
  cte_name : String
  /// Aligned 1-to-1 with `decl.relation.columns` (`None` for `Wildcard` slots).
  pos_cols : Array[CtePosCol?]
}

///|
/// Metadata about a concrete column provided by the current stage's `FROM` source.
priv struct SourceColInfo {
  phys_name : String
  /// True if this column came from a `TableDecl` CTE that already projects it under
  /// its own name alongside `*` (so selecting both `*` and this unmodified column skips duplication).
  skip_when_wildcard_selected : Bool
  /// Owning `TableRef.id` (for wildcard deduplication check).
  owner_tref_id : Int32?
}

///|
/// Mutable planner state for one SQL stage between CTE split boundaries.
priv struct StageState {
  /// Pre-quoted `FROM` target (table path or CTE name).
  from_sql : String
  /// Pre-quoted qualifier usable as `qual.col` in `ORDER BY` alias-capture disambiguation.
  table_qualifier : String
  /// Explicit `cid` -> `SourceColInfo` mappings exposed by `from_sql`.
  source_cols : Map[Int32, SourceColInfo]
  /// `TableRef.id` values whose wildcard columns are exposed directly by `from_sql`.
  active_tref_ids : Map[Int32, Bool]
  /// `cid`s representing wildcards exposed by `from_sql`, mapped to their owning `TableRef.id`.
  wildcard_cids : Map[Int32, Int32]
  /// Scalar `Compute`s defined in (or deferred into) this stage.
  stage_computes : Map[Int32, @rq.Compute]
  /// `WHERE` predicates accumulated in this stage.
  wheres : Array[@rq.Expr]
  /// Active `ORDER BY` carried in this stage.
  mut order_by : Array[@rq.ColumnSort]
  /// Active `LIMIT` / `OFFSET` clause if a non-no-op `Take` has been applied.
  mut take : LimitClause?
  /// True once a non-no-op `Take` has been applied in this stage.
  mut has_take : Bool
}

///|
/// Stateful Anchor CTE planner converting an `@rq.Query` into a `SqlPlan`.
priv struct Planner {
  query : @rq.Query
  dialect : Dialect
  limits : @rq.CompileLimits
  budget : RenderBudget
  /// Lowercased last segments of all `ExternRef` tables to prevent SQLite `circular reference`.
  reserved_table_names : Map[String, Bool]
  ctes : Array[SqlCte]
  mut next_cte_idx : Int32
  mut next_expr_idx : Int32
  /// Cached CTEs for `TableDecl.id` when `force_alias_extra_singles == false`.
  materialized_open : Map[Int32, MaterializedTable]
  /// Cached CTEs for `TableDecl.id` when `force_alias_extra_singles == true` (closed consumers).
  materialized_closed : Map[Int32, MaterializedTable]
  /// Active `TableDecl.id` stack to reject cyclic `TableDecl` graphs in malformed IR.
  active_table_decls : Array[Int32]
}

///|
fn Planner::new(
  query : @rq.Query,
  dialect : Dialect,
  limits : @rq.CompileLimits,
) -> Planner {
  let reserved : Map[String, Bool] = Map([])
  for decl in query.tables {
    match decl.relation.kind {
      ExternRef(parts) =>
        if !parts.is_empty() {
          let last = parts[parts.length() - 1]
          reserved.set(ascii_to_lower(last), true)
        }
      _ => ()
    }
  }
  {
    query,
    dialect,
    limits,
    budget: RenderBudget::new(limits),
    reserved_table_names: reserved,
    ctes: [],
    next_cte_idx: 0,
    next_expr_idx: 0,
    materialized_open: Map([]),
    materialized_closed: Map([]),
    active_table_decls: [],
  }
}

///|
/// Allocate the next deterministic CTE name (`table_0`, `table_1`, ...), skipping any
/// name that collides (case-insensitively) with an external table and enforcing `max_cte_count`.
fn Planner::alloc_cte_name(
  self : Planner,
  span : @syntax.Span,
) -> Result[String, SqlError] {
  let next_total : Int32 = self.ctes.length() + 1
  if next_total > self.limits.max_cte_count {
    return Err(
      SqlError::new(
        CteLimitExceeded,
        "CTE count exceeds limit of \{self.limits.max_cte_count}",
        span,
        hint="simplify the query or raise CompileLimits::max_cte_count",
      ),
    )
  }
  while true {
    let candidate = "table_" + self.next_cte_idx.to_string()
    self.next_cte_idx += 1
    if !self.reserved_table_names.contains(candidate) {
      return Ok(candidate)
    }
  }
  Ok("table_0")
}

///|
/// Allocate a fresh non-colliding internal column alias `_expr_N` not in `used_lower` or `reserved_lower`.
fn Planner::alloc_internal_col_name(
  self : Planner,
  used_lower : Map[String, Bool],
  reserved_lower : Map[String, Bool],
) -> String {
  while true {
    let candidate = "_expr_" + self.next_expr_idx.to_string()
    self.next_expr_idx += 1
    if !used_lower.contains(candidate) && !reserved_lower.contains(candidate) {
      used_lower.set(candidate, true)
      return candidate
    }
  }
  "_expr_0"
}

///|
/// Check whether `cid` refers to a `TableWildcard` column in `query.columns`.
fn Planner::is_wildcard_cid(self : Planner, cid : Int32) -> Bool {
  match self.query.column_meta(cid) {
    Some(meta) =>
      match meta.origin {
        TableWildcard(_, _) => true
        _ => false
      }
    None => false
  }
}

///|
/// Validate that `cid` exists in `query.columns`.
fn Planner::require_column_meta(
  self : Planner,
  cid : Int32,
  span : @syntax.Span,
) -> Result[@rq.ColumnMeta, SqlError] {
  match self.query.column_meta(cid) {
    Some(meta) => Ok(meta)
    None =>
      Err(
        SqlError::new(
          InvalidIr,
          "column id \{cid} does not exist in Query.columns",
          span,
        ),
      )
  }
}

///|
/// Validate that `tid` exists in `query.tables`.
fn Planner::require_table_decl(
  self : Planner,
  tid : Int32,
  span : @syntax.Span,
) -> Result[@rq.TableDecl, SqlError] {
  match self.query.table_decl(tid) {
    Some(decl) => Ok(decl)
    None =>
      Err(
        SqlError::new(
          InvalidIr,
          "table id \{tid} does not exist in Query.tables",
          span,
        ),
      )
  }
}

///|
/// Entry point: plan the root `@rq.Query` into a `SqlPlan`.
fn Planner::plan_query(self : Planner) -> Result[SqlPlan, SqlError] {
  let main_body = match self.plan_relation(self.query.relation, false) {
    Ok(b) => b
    Err(e) => return Err(e)
  }
  Ok({ ctes: self.ctes, main: main_body, })
}

///|
/// Plan a standalone `@rq.Relation` (either as the top-level query or as a CTE body).
fn Planner::plan_relation(
  self : Planner,
  rel : @rq.Relation,
  is_cte : Bool,
) -> Result[SqlBody, SqlError] {
  match rel.kind {
    Loop(_, _, _) =>
      Err(
        SqlError::new(
          UnsupportedTransform,
          "recursive `loop` relation is not supported in Commit 3 SQL backend",
          rel.span,
        ),
      )
    ExternRef(parts) => {
      let from_sql = match quote_table_path(parts, rel.span) {
        Ok(q) => q
        Err(e) => return Err(e)
      }
      Ok(
        Select({
          items: [Wildcard],
          from: Some(from_sql),
          wheres: [],
          order_by: [],
          limit: None,
        }),
      )
    }
    Literal(col_names, rows) =>
      self.build_literal_union_all(col_names, rows, rel.span)
    SString(parts) => self.build_sstring_body(parts, rel.span)
    Pipeline(transforms) =>
      match self.plan_pipeline(transforms, rel.span, is_cte, false) {
        Ok((body, _)) => Ok(body)
        Err(e) => Err(e)
      }
  }
}

///|
/// Build a `SELECT v1 AS c1, ... UNION ALL SELECT ...` body from `RelationKind::Literal`.
fn Planner::build_literal_union_all(
  self : Planner,
  col_names : Array[String],
  rows : Array[Array[@rq.Expr]],
  span : @syntax.Span,
) -> Result[SqlBody, SqlError] {
  if col_names.is_empty() || rows.is_empty() {
    return Err(
      SqlError::new(
        InvalidIr,
        "inline table literal must have at least one column and one row",
        span,
      ),
    )
  }
  let quoted_cols : Array[String] = []
  for cname in col_names {
    match quote_ident(cname, span) {
      Ok(q) => quoted_cols.push(q)
      Err(e) => return Err(e)
    }
  }
  let empty_ctx : ExprRenderCtx = {
    query: self.query,
    dialect: self.dialect,
    bindings: Map([]),
    table_qualifier: None,
    order_by_aliases: None,
    order_by_has_wildcard: false,
    expanding_cids: [],
    budget: self.budget,
  }
  let selects : Array[SqlSelect] = []
  for row_idx in 0..<rows.length() {
    let row = rows[row_idx]
    if row.length() != col_names.length() {
      return Err(
        SqlError::new(
          InvalidIr,
          "inline table literal row \{row_idx} has \{row.length()} value(s), expected \{col_names.length()}",
          span,
        ),
      )
    }
    let items : Array[SqlSelectItem] = []
    for col_idx in 0..<row.length() {
      let rendered = match render_expr(row[col_idx], empty_ctx) {
        Ok(r) => r
        Err(e) => return Err(e)
      }
      let alias_opt : String? = if row_idx == 0 {
        Some(quoted_cols[col_idx])
      } else {
        None
      }
      items.push(Expr(rendered.sql, alias_opt))
    }
    selects.push({ items, from: None, wheres: [], order_by: [], limit: None, })
  }
  if selects.length() == 1 {
    Ok(Select(selects[0]))
  } else {
    Ok(UnionAll(selects))
  }
}

///|
/// Render a `RelationKind::SString` into `SqlBody::RawSql`.
fn Planner::build_sstring_body(
  self : Planner,
  parts : Array[@rq.InterpolatePart],
  span : @syntax.Span,
) -> Result[SqlBody, SqlError] {
  let empty_ctx : ExprRenderCtx = {
    query: self.query,
    dialect: self.dialect,
    bindings: Map([]),
    table_qualifier: None,
    order_by_aliases: None,
    order_by_has_wildcard: false,
    expanding_cids: [],
    budget: self.budget,
  }
  let rendered = match render_sstring_parts(parts, span, empty_ctx) {
    Ok(s) => s
    Err(e) => return Err(e)
  }
  let trimmed = trim_ascii_ws(rendered)
  if trimmed.is_empty() {
    return Err(SqlError::new(InvalidIr, "empty s-string relation", span))
  }
  Ok(RawSql(trimmed))
}

///|
/// Validate pipeline structure and reject unsupported transforms/features upfront
/// so nothing is ever silently dropped.
fn Planner::validate_pipeline(
  self : Planner,
  transforms : Array[@rq.Transform],
  span : @syntax.Span,
) -> Result[Unit, SqlError] {
  if transforms.length() < 2 {
    return Err(
      SqlError::new(
        InvalidIr,
        "pipeline must begin with `From` and end with `Select`",
        span,
      ),
    )
  }
  match transforms[0] {
    From(_) => ()
    _ =>
      return Err(
        SqlError::new(
          InvalidIr,
          "pipeline must begin with `Transform::From`",
          span,
        ),
      )
  }
  match transforms[transforms.length() - 1] {
    Select(cids) =>
      if cids.is_empty() {
        return Err(
          SqlError::new(InvalidIr, "final `Select` cannot be empty", span),
        )
      }
    _ =>
      return Err(
        SqlError::new(
          InvalidIr,
          "pipeline must end with `Transform::Select`",
          span,
        ),
      )
  }
  for i in 1..<transforms.length() {
    match transforms[i] {
      From(_) =>
        return Err(
          SqlError::new(
            InvalidIr,
            "unexpected `From` transform after index 0 in pipeline",
            span,
          ),
        )
      Compute(comp) => {
        if comp.window is Some(_) {
          return Err(
            SqlError::new(
              UnsupportedFeature,
              "window functions are not supported in Commit 3 SQL backend",
              comp.span,
            ),
          )
        }
        if comp.is_aggregation {
          return Err(
            SqlError::new(
              UnsupportedFeature,
              "aggregate computations are not supported in Commit 3 SQL backend",
              comp.span,
            ),
          )
        }
      }
      Aggregate(_, _) =>
        return Err(
          SqlError::new(
            UnsupportedTransform,
            "`aggregate` / `group` is not supported in Commit 3 SQL backend",
            span,
          ),
        )
      Join(_, _, _, jspan) =>
        return Err(
          SqlError::new(
            UnsupportedTransform,
            "`join` is not supported in Commit 3 SQL backend",
            jspan,
          ),
        )
      SetOp(_, _, _, sspan) =>
        return Err(
          SqlError::new(
            UnsupportedTransform,
            "set operations (`append`/`remove`/`intersect`) are not supported in Commit 3 SQL backend",
            sspan,
          ),
        )
      Take(take) =>
        if !take.partition.is_empty() {
          return Err(
            SqlError::new(
              UnsupportedFeature,
              "partitioned `take` (top-N per group) is not supported in Commit 3 SQL backend",
              span,
            ),
          )
        }
      Select(cids) => {
        if cids.is_empty() {
          return Err(
            SqlError::new(InvalidIr, "`Select` transform cannot be empty", span),
          )
        }
        for cid in cids {
          match self.require_column_meta(cid, span) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
        }
      }
      Filter(_) => ()
      Sort(sorts) =>
        for cs in sorts {
          match self.require_column_meta(cs.column, span) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
        }
    }
  }
  Ok(())
}

///|
/// Check whether the next `Select` at or after `from_idx` contains any `TableWildcard` `cid`.
fn Planner::downstream_has_wildcard(
  self : Planner,
  transforms : Array[@rq.Transform],
  from_idx : Int32,
) -> Bool {
  for i in from_idx..<transforms.length() {
    match transforms[i] {
      Select(cids) => {
        for cid in cids {
          if self.is_wildcard_cid(cid) {
            return true
          }
        }
        return false
      }
      _ => ()
    }
  }
  false
}

///|
/// Collect all `cid`s needed from before `from_idx` by transforms `from_idx..len`
/// plus any `carried_sort` propagated across a CTE split.
/// Orders `Select` output `cid`s first (preserving natural projection order), then remaining live `cid`s.
fn collect_live_cids(
  transforms : Array[@rq.Transform],
  from_idx : Int32,
  carried_sort : Array[@rq.ColumnSort],
) -> Array[Int32] {
  let defined_after : Map[Int32, Bool] = Map([])
  for i in from_idx..<transforms.length() {
    match transforms[i] {
      Compute(comp) => defined_after.set(comp.id, true)
      _ => ()
    }
  }
  let needed_all : Array[Int32] = []
  let seen : Map[Int32, Bool] = Map([])
  let add_if_live = fn(cid : Int32) -> Unit {
    if !defined_after.contains(cid) && !seen.contains(cid) {
      seen.set(cid, true)
      needed_all.push(cid)
    }
  }
  // Prefer final/next Select order first for cleaner CTE projection lists.
  for i in from_idx..<transforms.length() {
    match transforms[i] {
      Select(cids) => {
        for cid in cids {
          add_if_live(cid)
        }
        break
      }
      _ => ()
    }
  }
  for i in from_idx..<transforms.length() {
    match transforms[i] {
      Filter(pred) => {
        let refs : Array[Int32] = []
        let rseen : Map[Int32, Bool] = Map([])
        collect_expr_cids(pred, refs, rseen)
        for cid in refs {
          add_if_live(cid)
        }
      }
      Compute(comp) => {
        let refs : Array[Int32] = []
        let rseen : Map[Int32, Bool] = Map([])
        collect_expr_cids(comp.expr, refs, rseen)
        for cid in refs {
          add_if_live(cid)
        }
      }
      Sort(sorts) =>
        for cs in sorts {
          add_if_live(cs.column)
        }
      Take(take) => {
        for cs in take.sort {
          add_if_live(cs.column)
        }
        match take.range_start {
          Some(e) => {
            let refs : Array[Int32] = []
            let rseen : Map[Int32, Bool] = Map([])
            collect_expr_cids(e, refs, rseen)
            for cid in refs {
              add_if_live(cid)
            }
          }
          None => ()
        }
        match take.range_end {
          Some(e) => {
            let refs : Array[Int32] = []
            let rseen : Map[Int32, Bool] = Map([])
            collect_expr_cids(e, refs, rseen)
            for cid in refs {
              add_if_live(cid)
            }
          }
          None => ()
        }
      }
      Select(cids) =>
        for cid in cids {
          add_if_live(cid)
        }
      _ => ()
    }
  }
  for cs in carried_sort {
    add_if_live(cs.column)
  }
  needed_all
}

///|
/// Remap `ColumnRef(cid)` inside an `@rq.Expr` according to `remap`.
fn remap_expr(expr : @rq.Expr, remap : Map[Int32, Int32]) -> @rq.Expr {
  let kind : @rq.ExprKind = match expr.kind {
    ColumnRef(cid) =>
      match remap.get(cid) {
        Some(mapped) => ColumnRef(mapped)
        None => ColumnRef(cid)
      }
    Literal(l) => Literal(l)
    Param(p) => Param(p)
    Unary(op, inner) => Unary(op, remap_expr(inner, remap))
    Binary(op, l, r) => Binary(op, remap_expr(l, remap), remap_expr(r, remap))
    BuiltinCall(name, args) => {
      let next : Array[@rq.Expr] = []
      for a in args {
        next.push(remap_expr(a, remap))
      }
      BuiltinCall(name, next)
    }
    Cast(inner, ty) => Cast(remap_expr(inner, remap), ty)
    Case(branches, otherwise) => {
      let next_br : Array[(@rq.Expr, @rq.Expr)] = []
      for br in branches {
        let (c, v) = br
        next_br.push((remap_expr(c, remap), remap_expr(v, remap)))
      }
      let next_o = match otherwise {
        Some(o) => Some(remap_expr(o, remap))
        None => None
      }
      Case(next_br, next_o)
    }
    SString(parts) => SString(remap_interp_parts(parts, remap))
    FString(parts) => FString(remap_interp_parts(parts, remap))
    Array(items) => {
      let next : Array[@rq.Expr] = []
      for it in items {
        next.push(remap_expr(it, remap))
      }
      Array(next)
    }
    Range(s_opt, e_opt) => {
      let ns = match s_opt {
        Some(s) => Some(remap_expr(s, remap))
        None => None
      }
      let ne = match e_opt {
        Some(e) => Some(remap_expr(e, remap))
        None => None
      }
      Range(ns, ne)
    }
  }
  { kind, span: expr.span, }
}

///|
fn remap_interp_parts(
  parts : Array[@rq.InterpolatePart],
  remap : Map[Int32, Int32],
) -> Array[@rq.InterpolatePart] {
  let out : Array[@rq.InterpolatePart] = []
  for p in parts {
    match p {
      Literal(s) => out.push(Literal(s))
      Expr(e, fmt) => out.push(Expr(remap_expr(e, remap), fmt))
    }
  }
  out
}

///|
fn remap_sorts(
  sorts : Array[@rq.ColumnSort],
  remap : Map[Int32, Int32],
) -> Array[@rq.ColumnSort] {
  let out : Array[@rq.ColumnSort] = []
  for cs in sorts {
    let mapped = match remap.get(cs.column) {
      Some(m) => m
      None => cs.column
    }
    out.push({ direction: cs.direction, column: mapped, })
  }
  out
}

///|
fn remap_transform(
  tr : @rq.Transform,
  remap : Map[Int32, Int32],
) -> @rq.Transform {
  match tr {
    Compute(comp) =>
      Compute({
        id: comp.id,
        expr: remap_expr(comp.expr, remap),
        window: comp.window,
        is_aggregation: comp.is_aggregation,
        name: comp.name,
        span: comp.span,
      })
    Filter(pred) => Filter(remap_expr(pred, remap))
    Sort(sorts) => Sort(remap_sorts(sorts, remap))
    Take(take) =>
      Take({
        range_start: match take.range_start {
          Some(e) => Some(remap_expr(e, remap))
          None => None
        },
        range_end: match take.range_end {
          Some(e) => Some(remap_expr(e, remap))
          None => None
        },
        partition: take.partition,
        sort: remap_sorts(take.sort, remap),
      })
    Select(cids) => {
      let next : Array[Int32] = []
      for cid in cids {
        match remap.get(cid) {
          Some(m) => next.push(m)
          None => next.push(cid)
        }
      }
      Select(next)
    }
    other => other
  }
}

///|
/// Check whether a `TableDecl` `Pipeline` contains both `Wildcard` and at least one
/// extra `Single` column in its output schema.
fn table_decl_has_wildcard_and_singles(decl : @rq.TableDecl) -> Bool {
  let mut has_wc = false
  let mut has_single = false
  for col in decl.relation.columns {
    match col {
      Wildcard => has_wc = true
      Single(_) => has_single = true
    }
  }
  has_wc && has_single
}

///|
/// Check whether an open-`*` consumer referencing a `Pipeline` `TableDecl` with
/// `Wildcard` + `Single` must inline `decl` to avoid shadowing old columns or leaking `_expr_N`:
/// true if `decl` has anonymous extra columns, shadowing column names, OR if the consumer
/// references any of `decl`'s extra `Single` columns in `Filter`/`Sort`/`Compute`.
fn Planner::open_consumer_must_inline_table_decl(
  self : Planner,
  decl : @rq.TableDecl,
  tref : @rq.TableRef,
  transforms : Array[@rq.Transform],
) -> Bool {
  if !table_decl_has_wildcard_and_singles(decl) {
    return false
  }
  let extra_single_cids : Map[Int32, Bool] = Map([])
  let extra_single_names : Map[String, Bool] = Map([])
  let decl_col_count = decl.relation.columns.length()
  for i in 0..<decl_col_count {
    match decl.relation.columns[i] {
      Single(None) => return true
      Single(Some(name)) => {
        extra_single_names.set(ascii_to_lower(name), true)
        if i < tref.columns.length() {
          let (_, cid) = tref.columns[i]
          extra_single_cids.set(cid, true)
        }
      }
      Wildcard => ()
    }
  }
  // Check whether any column referenced inside `decl` itself (`Compute`, `Filter`, `Sort`, `Take.sort`)
  // has a `TableColumn` with the same name as an extra `Single` column (shadowing).
  let cid_shadows_extra = fn(rcid : Int32) -> Bool {
    match self.query.column_meta(rcid) {
      Some(meta) =>
        match meta.origin {
          TableColumn(_, _, cname) =>
            extra_single_names.contains(ascii_to_lower(cname))
          _ => false
        }
      None => false
    }
  }
  match decl.relation.kind {
    Pipeline(inner_trs) =>
      for tr in inner_trs {
        match tr {
          Compute(comp) => {
            let refs : Array[Int32] = []
            let seen : Map[Int32, Bool] = Map([])
            collect_expr_cids(comp.expr, refs, seen)
            for rcid in refs {
              if cid_shadows_extra(rcid) {
                return true
              }
            }
          }
          Filter(pred) => {
            let refs : Array[Int32] = []
            let seen : Map[Int32, Bool] = Map([])
            collect_expr_cids(pred, refs, seen)
            for rcid in refs {
              if cid_shadows_extra(rcid) {
                return true
              }
            }
          }
          Sort(sorts) =>
            for cs in sorts {
              if cid_shadows_extra(cs.column) {
                return true
              }
            }
          Take(take) =>
            for cs in take.sort {
              if cid_shadows_extra(cs.column) {
                return true
              }
            }
          _ => ()
        }
      }
    _ => ()
  }
  // Check whether the outer pipeline references any of the extra Single cids in Filter / Sort / Compute.
  for i in 1..<transforms.length() {
    match transforms[i] {
      Filter(pred) => {
        let refs : Array[Int32] = []
        let seen : Map[Int32, Bool] = Map([])
        collect_expr_cids(pred, refs, seen)
        for cid in refs {
          if extra_single_cids.contains(cid) {
            return true
          }
        }
      }
      Compute(comp) => {
        let refs : Array[Int32] = []
        let seen : Map[Int32, Bool] = Map([])
        collect_expr_cids(comp.expr, refs, seen)
        for cid in refs {
          if extra_single_cids.contains(cid) {
            return true
          }
        }
      }
      Sort(sorts) =>
        for cs in sorts {
          if extra_single_cids.contains(cs.column) {
            return true
          }
        }
      Take(take) =>
        for cs in take.sort {
          if extra_single_cids.contains(cs.column) {
            return true
          }
        }
      _ => ()
    }
  }
  false
}

///|
/// Recursively check (with cycle detection) whether a `Pipeline` `TableDecl` ends with
/// an unconsumed trailing `Sort` (either a `Sort` not closed by a terminal `Take`, a
/// post-`Take` stage inheriting `Take`'s active sort, or an upstream `From` `TableDecl`
/// with a trailing untaken `Sort` when this pipeline adds neither `Take` nor `Sort`).
fn Planner::table_decl_has_trailing_untaken_sort(
  self : Planner,
  decl : @rq.TableDecl,
) -> Bool {
  self.table_decl_has_trailing_untaken_sort_inner(decl, [])
}

///|
fn Planner::table_decl_has_trailing_untaken_sort_inner(
  self : Planner,
  decl : @rq.TableDecl,
  visited : Array[Int32],
) -> Bool {
  if visited.contains(decl.id) {
    return false
  }
  match decl.relation.kind {
    Pipeline(trs) => {
      if trs.length() < 2 {
        return false
      }
      let mut has_active_sort = false
      let mut stage_has_take = false
      let last_idx = trs.length() - 1
      for i in 1..<last_idx {
        match trs[i] {
          Sort(_) => {
            has_active_sort = true
            stage_has_take = false
          }
          Take(take) => {
            if !take.sort.is_empty() {
              has_active_sort = true
            }
            match eval_take_clause(take, decl.relation.span) {
              Ok(NoOp) => ()
              _ => stage_has_take = true
            }
          }
          Filter(_) | Compute(_) | Select(_) =>
            if stage_has_take {
              stage_has_take = false
            }
          _ => ()
        }
      }
      if has_active_sort && !stage_has_take {
        return true
      }
      if !has_active_sort && !stage_has_take {
        match trs[0] {
          From(inner_tref) =>
            match self.query.table_decl(inner_tref.source) {
              Some(upstream) => {
                let next_visited = visited.copy()
                next_visited.push(decl.id)
                return self.table_decl_has_trailing_untaken_sort_inner(
                  upstream, next_visited,
                )
              }
              None => ()
            }
          _ => ()
        }
      }
      false
    }
    _ => false
  }
}

///|
/// Materialize a `TableDecl` as a CTE (cached by `decl.id` and closed/open mode) and return its metadata.
fn Planner::materialize_table_decl(
  self : Planner,
  decl : @rq.TableDecl,
  force_alias_extra_singles : Bool,
  span : @syntax.Span,
) -> Result[MaterializedTable, SqlError] {
  let cache = if force_alias_extra_singles {
    self.materialized_closed
  } else {
    self.materialized_open
  }
  match cache.get(decl.id) {
    Some(existing) => return Ok(existing)
    None => ()
  }
  if self.active_table_decls.contains(decl.id) {
    return Err(
      SqlError::new(
        InvalidIr,
        "cyclic table declaration dependency detected for table id \{decl.id}",
        span,
      ),
    )
  }
  self.active_table_decls.push(decl.id)
  let res : Result[MaterializedTable, SqlError] = match decl.relation.kind {
    Loop(_, _, _) =>
      Err(
        SqlError::new(
          UnsupportedTransform,
          "recursive `loop` table is not supported in Commit 3 SQL backend",
          decl.relation.span,
        ),
      )
    ExternRef(parts) => {
      let from_sql = match quote_table_path(parts, decl.relation.span) {
        Ok(q) => q
        Err(e) => {
          let _ = self.active_table_decls.pop()
          return Err(e)
        }
      }
      let cte_name = match self.alloc_cte_name(span) {
        Ok(n) => n
        Err(e) => {
          let _ = self.active_table_decls.pop()
          return Err(e)
        }
      }
      self.ctes.push({
        name: cte_name,
        body: Select({
          items: [Wildcard],
          from: Some(from_sql),
          wheres: [],
          order_by: [],
          limit: None,
        }),
      })
      Ok({ cte_name, pos_cols: [None], })
    }
    Literal(col_names, rows) => {
      let body = match
        self.build_literal_union_all(col_names, rows, decl.relation.span) {
        Ok(b) => b
        Err(e) => {
          let _ = self.active_table_decls.pop()
          return Err(e)
        }
      }
      let cte_name = match self.alloc_cte_name(span) {
        Ok(n) => n
        Err(e) => {
          let _ = self.active_table_decls.pop()
          return Err(e)
        }
      }
      self.ctes.push({ name: cte_name, body, })
      let pos_cols : Array[CtePosCol?] = []
      for cname in col_names {
        pos_cols.push(
          Some({ phys_name: cname, projected_with_wildcard_same_name: false, }),
        )
      }
      Ok({ cte_name, pos_cols, })
    }
    SString(parts) => {
      let body = match self.build_sstring_body(parts, decl.relation.span) {
        Ok(b) => b
        Err(e) => {
          let _ = self.active_table_decls.pop()
          return Err(e)
        }
      }
      let cte_name = match self.alloc_cte_name(span) {
        Ok(n) => n
        Err(e) => {
          let _ = self.active_table_decls.pop()
          return Err(e)
        }
      }
      self.ctes.push({ name: cte_name, body, })
      Ok({ cte_name, pos_cols: [None], })
    }
    Pipeline(inner_trs) =>
      match
        self.plan_pipeline(
          inner_trs,
          decl.relation.span,
          true,
          force_alias_extra_singles,
        ) {
        Ok((body, pos_cols)) => {
          let cte_name = match self.alloc_cte_name(span) {
            Ok(n) => n
            Err(e) => {
              let _ = self.active_table_decls.pop()
              return Err(e)
            }
          }
          self.ctes.push({ name: cte_name, body, })
          Ok({ cte_name, pos_cols, })
        }
        Err(e) => Err(e)
      }
  }
  let _ = self.active_table_decls.pop()
  match res {
    Ok(mat) => {
      cache.set(decl.id, mat)
      Ok(mat)
    }
    Err(e) => Err(e)
  }
}

///|
/// Check whether a pipeline `[From(tref), Select(final_cids)]` on a `Literal` table is an
/// exact identity projection (same columns in exact order with no renaming/subsetting).
fn Planner::is_identity_literal_pipeline(
  self : Planner,
  col_names : Array[String],
  tref : @rq.TableRef,
  transforms : Array[@rq.Transform],
) -> Bool {
  if transforms.length() != 2 {
    return false
  }
  match transforms[1] {
    Select(final_cids) => {
      if final_cids.length() != col_names.length() ||
        tref.columns.length() < col_names.length() {
        return false
      }
      for i in 0..<col_names.length() {
        let (_, expected_cid) = tref.columns[i]
        if final_cids[i] != expected_cid {
          return false
        }
        match self.query.column_meta(final_cids[i]) {
          Some(meta) =>
            match meta.name {
              Some(n) if n == col_names[i] => ()
              _ => return false
            }
          None => return false
        }
      }
      true
    }
    _ => false
  }
}

///|
/// Check whether a pipeline `[From(tref), Select([wc_cid])]` on an `SString` relation is a
/// pure pass-through with no subsequent transforms.
fn is_passthrough_sstring_pipeline(
  tref : @rq.TableRef,
  transforms : Array[@rq.Transform],
) -> Bool {
  if transforms.length() != 2 {
    return false
  }
  match transforms[1] {
    Select([cid]) => {
      for pair in tref.columns {
        match pair {
          (Wildcard, wc_cid) if wc_cid == cid => return true
          _ => ()
        }
      }
      false
    }
    _ => false
  }
}

///|
/// Core Anchor CTE planner for a `RelationKind::Pipeline(transforms)`.
/// Returns `(body, positional_cte_columns)` where `positional_cte_columns` is populated
/// when `is_cte == true` to support positional `TableDecl` column mapping in outer queries.
fn Planner::plan_pipeline(
  self : Planner,
  raw_transforms : Array[@rq.Transform],
  span : @syntax.Span,
  is_cte : Bool,
  force_alias_extra_singles : Bool,
) -> Result[(SqlBody, Array[CtePosCol?]), SqlError] {
  match self.validate_pipeline(raw_transforms, span) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  // Iteratively inline `From(tref)` pointing to a `Pipeline` `TableDecl` when:
  // 1. `decl` has an unconsumed trailing `Sort` (preserving sort order in both SQLite and ANSI SQL
  //    whether the consumer is closed or open), OR
  // 2. the consumer is open `*` and materializing the CTE would cause shadowing or `_expr_N` leakage.
  let mut transforms = raw_transforms
  let inlined_tref_ids : Map[Int32, Bool] = Map([])
  let inlined_decls : Array[Int32] = []
  let mut inline_steps : Int32 = 0
  while true {
    guard transforms[0] is From(tref) else { break }
    let decl = match self.require_table_decl(tref.source, span) {
      Ok(d) => d
      Err(e) => return Err(e)
    }
    let consumer_is_open = self.downstream_has_wildcard(transforms, 1)
    let must_inline_for_sort = self.table_decl_has_trailing_untaken_sort(decl)
    let must_inline_for_open = consumer_is_open &&
      self.open_consumer_must_inline_table_decl(decl, tref, transforms)
    if must_inline_for_sort || must_inline_for_open {
      guard decl.relation.kind is Pipeline(inner_trs) else { break }
      if inlined_decls.contains(decl.id) ||
        self.active_table_decls.contains(decl.id) {
        return Err(
          SqlError::new(
            InvalidIr,
            "cyclic table declaration detected while inlining table id \{decl.id}",
            span,
          ),
        )
      }
      inline_steps += 1
      if inline_steps > self.limits.max_cte_count + 16 {
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "nested table declaration inlining depth exceeded safety limit",
            span,
          ),
        )
      }
      match self.validate_pipeline(inner_trs, decl.relation.span) {
        Ok(_) => ()
        Err(e) => return Err(e)
      }
      guard inner_trs[inner_trs.length() - 1] is Select(inner_sel_cids) else {
        return Err(
          SqlError::new(
            InvalidIr,
            "table declaration pipeline must end with `Select`",
            decl.relation.span,
          ),
        )
      }
      if inner_sel_cids.length() != decl.relation.columns.length() ||
        tref.columns.length() < decl.relation.columns.length() {
        return Err(
          SqlError::new(
            InvalidIr,
            "table declaration `Select` columns do not match `Relation.columns`",
            decl.relation.span,
          ),
        )
      }
      inlined_decls.push(decl.id)
      inlined_tref_ids.set(tref.id, true)
      let remap : Map[Int32, Int32] = Map([])
      for i in 0..<inner_sel_cids.length() {
        let (_, outer_cid) = tref.columns[i]
        remap.set(outer_cid, inner_sel_cids[i])
      }
      let merged : Array[@rq.Transform] = [inner_trs[0]]
      for i in 1..<(inner_trs.length() - 1) {
        merged.push(inner_trs[i])
      }
      for i in 1..<transforms.length() {
        merged.push(remap_transform(transforms[i], remap))
      }
      transforms = merged
      match self.validate_pipeline(transforms, span) {
        Ok(_) => ()
        Err(e) => return Err(e)
      }
    } else {
      break
    }
  }
  guard transforms[0] is From(initial_tref) else {
    return Err(
      SqlError::new(InvalidIr, "pipeline must begin with `From`", span),
    )
  }
  let initial_decl = match self.require_table_decl(initial_tref.source, span) {
    Ok(d) => d
    Err(e) => return Err(e)
  }
  // Fast paths for direct top-level Literal and SString relations without extra transforms.
  if !is_cte {
    match initial_decl.relation.kind {
      Literal(col_names, rows) if self.is_identity_literal_pipeline(
          col_names, initial_tref, transforms,
        ) =>
        match
          self.build_literal_union_all(
            col_names,
            rows,
            initial_decl.relation.span,
          ) {
          Ok(body) => return Ok((body, []))
          Err(e) => return Err(e)
        }
      SString(parts) if is_passthrough_sstring_pipeline(
          initial_tref, transforms,
        ) =>
        match self.build_sstring_body(parts, initial_decl.relation.span) {
          Ok(body) => return Ok((body, []))
          Err(e) => return Err(e)
        }
      _ => ()
    }
  }
  // Initialize Stage 0 from `initial_tref`.
  let consumer_is_closed = !self.downstream_has_wildcard(transforms, 1)
  let stage = match
    self.init_stage_from_tref(
      initial_tref, initial_decl, consumer_is_closed, inlined_tref_ids, span,
    ) {
    Ok(s) => s
    Err(e) => return Err(e)
  }
  // Walk intermediate transforms 1 ..< transforms.length() - 1.
  let mut cur = stage
  let last_idx = transforms.length() - 1
  for i in 1..<last_idx {
    let tr = transforms[i]
    let open_after = self.downstream_has_wildcard(transforms, i)
    match tr {
      Compute(comp) => {
        if cur.has_take {
          cur = match
            self.split_stage_into_cte(cur, transforms, i, open_after, span) {
            Ok(next) => next
            Err(e) => return Err(e)
          }
        } else if !open_after && self.expr_uses_stage_compute(comp.expr, cur) {
          cur = match
            self.split_stage_into_cte(cur, transforms, i, false, span) {
            Ok(next) => next
            Err(e) => return Err(e)
          }
        }
        cur.stage_computes.set(comp.id, comp)
      }
      Filter(pred) => {
        if cur.has_take {
          cur = match
            self.split_stage_into_cte(cur, transforms, i, open_after, span) {
            Ok(next) => next
            Err(e) => return Err(e)
          }
        } else if !open_after && self.expr_uses_stage_compute(pred, cur) {
          cur = match
            self.split_stage_into_cte(cur, transforms, i, false, span) {
            Ok(next) => next
            Err(e) => return Err(e)
          }
        }
        cur.wheres.push(pred)
      }
      Sort(sorts) => {
        if cur.has_take {
          cur = match
            self.split_stage_into_cte(cur, transforms, i, open_after, span) {
            Ok(next) => next
            Err(e) => return Err(e)
          }
        }
        cur.order_by = sorts
      }
      Take(take) => {
        let clause = match eval_take_clause(take, span) {
          Ok(c) => c
          Err(e) => return Err(e)
        }
        if cur.has_take {
          cur = match
            self.split_stage_into_cte(cur, transforms, i, open_after, span) {
            Ok(next) => next
            Err(e) => return Err(e)
          }
        }
        if !take.sort.is_empty() {
          if cur.order_by.is_empty() {
            cur.order_by = take.sort
          } else if cur.order_by != take.sort {
            return Err(
              SqlError::new(
                UnsupportedFeature,
                "`take` specifies a sort order that conflicts with an earlier `sort` in the same stage",
                span,
                hint="place the desired `sort` directly before `take`",
              ),
            )
          }
        }
        match clause {
          NoOp => ()
          _ => {
            cur.take = Some(clause)
            cur.has_take = true
          }
        }
      }
      Select(mid_cids) =>
        // Intermediate non-final `Select` splits a CTE boundary.
        cur = match
          self.split_intermediate_select(cur, mid_cids, transforms, i, span) {
          Ok(next) => next
          Err(e) => return Err(e)
        }
      _ =>
        return Err(
          SqlError::new(
            UnsupportedTransform,
            "unsupported transform in SQL backend",
            span,
          ),
        )
    }
  }
  // Final `Select`.
  guard transforms[last_idx] is Select(final_cids) else {
    return Err(
      SqlError::new(InvalidIr, "pipeline must end with `Select`", span),
    )
  }
  if is_cte && !cur.has_take && !cur.order_by.is_empty() {
    return Err(
      SqlError::new(
        UnsupportedFeature,
        "CTE cannot preserve an unconsumed trailing `sort` without `take`",
        span,
        hint="move `sort` to the outer query or pair it with `take`",
      ),
    )
  }
  let emit_order_by = !is_cte || cur.has_take
  let (sel, pos_cols) = match
    self.render_stage_select(
      cur, final_cids, emit_order_by, is_cte, force_alias_extra_singles, span,
    ) {
    Ok(pair) => pair
    Err(e) => return Err(e)
  }
  Ok((Select(sel), pos_cols))
}

///|
/// Initialize Stage 0 from `From(tref)`, materializing any non-`ExternRef` `TableDecl`
/// as a topological CTE and populating `source_cols` + `wildcard_cids`.
fn Planner::init_stage_from_tref(
  self : Planner,
  tref : @rq.TableRef,
  decl : @rq.TableDecl,
  consumer_is_closed : Bool,
  inlined_tref_ids : Map[Int32, Bool],
  span : @syntax.Span,
) -> Result[StageState, SqlError] {
  let source_cols : Map[Int32, SourceColInfo] = Map([])
  let active_tref_ids : Map[Int32, Bool] = Map([])
  let wildcard_cids : Map[Int32, Int32] = Map([])
  for id, _ in inlined_tref_ids {
    active_tref_ids.set(id, true)
  }
  match decl.relation.kind {
    Loop(_, _, _) =>
      Err(
        SqlError::new(
          UnsupportedTransform,
          "recursive `loop` table is not supported in Commit 3 SQL backend",
          decl.relation.span,
        ),
      )
    ExternRef(parts) => {
      let from_sql = match quote_table_path(parts, decl.relation.span) {
        Ok(q) => q
        Err(e) => return Err(e)
      }
      let qual = match
        quote_ident(parts[parts.length() - 1], decl.relation.span) {
        Ok(q) => q
        Err(e) => return Err(e)
      }
      active_tref_ids.set(tref.id, true)
      for pair in tref.columns {
        match pair {
          (Wildcard, wc_cid) => wildcard_cids.set(wc_cid, tref.id)
          (Single(Some(col_name)), cid) =>
            source_cols.set(cid, {
              phys_name: col_name,
              skip_when_wildcard_selected: false,
              owner_tref_id: Some(tref.id),
            })
          (Single(None), _) =>
            return Err(
              SqlError::new(
                InvalidIdentifier,
                "external table column cannot have an empty/anonymous name",
                span,
              ),
            )
        }
      }
      Ok({
        from_sql,
        table_qualifier: qual,
        source_cols,
        active_tref_ids,
        wildcard_cids,
        stage_computes: Map([]),
        wheres: [],
        order_by: [],
        take: None,
        has_take: false,
      })
    }
    Literal(_, _) | SString(_) | Pipeline(_) => {
      let force_alias_extra = consumer_is_closed &&
        table_decl_has_wildcard_and_singles(decl)
      let mat = match
        self.materialize_table_decl(decl, force_alias_extra, span) {
        Ok(m) => m
        Err(e) => return Err(e)
      }
      let q_cte = match quote_ident(mat.cte_name, span) {
        Ok(q) => q
        Err(e) => return Err(e)
      }
      let mut has_wildcard = false
      for rel_col in decl.relation.columns {
        match rel_col {
          Wildcard => has_wildcard = true
          Single(_) => ()
        }
      }
      if has_wildcard {
        active_tref_ids.set(tref.id, true)
      }
      // Bind positional columns 0 ..< pos_cols.length() using the CTE's recorded physical names
      // (avoiding empty-string `TableColumn(..., "")` for anonymous CTE outputs!).
      let pos_count = mat.pos_cols.length()
      for i in 0..<tref.columns.length() {
        let (rel_col, cid) = tref.columns[i]
        if i < pos_count {
          match (rel_col, mat.pos_cols[i]) {
            (Wildcard, _) => wildcard_cids.set(cid, tref.id)
            (Single(_), Some(pcol)) =>
              source_cols.set(cid, {
                phys_name: pcol.phys_name,
                skip_when_wildcard_selected: pcol.projected_with_wildcard_same_name,
                owner_tref_id: Some(tref.id),
              })
            (Single(Some(cname)), None) =>
              source_cols.set(cid, {
                phys_name: cname,
                skip_when_wildcard_selected: false,
                owner_tref_id: Some(tref.id),
              })
            (Single(None), None) =>
              return Err(
                SqlError::new(
                  InvalidIr,
                  "anonymous CTE column at position \{i} has no mapped physical column name",
                  span,
                ),
              )
          }
        } else {
          // Wildcard-materialized columns appended after the positional schema.
          match rel_col {
            Wildcard => wildcard_cids.set(cid, tref.id)
            Single(Some(cname)) =>
              source_cols.set(cid, {
                phys_name: cname,
                skip_when_wildcard_selected: false,
                owner_tref_id: Some(tref.id),
              })
            Single(None) =>
              return Err(
                SqlError::new(
                  InvalidIdentifier,
                  "wildcard-materialized column cannot have an empty name",
                  span,
                ),
              )
          }
        }
      }
      Ok({
        from_sql: q_cte,
        table_qualifier: q_cte,
        source_cols,
        active_tref_ids,
        wildcard_cids,
        stage_computes: Map([]),
        wheres: [],
        order_by: [],
        take: None,
        has_take: false,
      })
    }
  }
}

///|
/// Check whether `expr` references any `cid` computed in `stage.stage_computes`.
fn Planner::expr_uses_stage_compute(
  self : Planner,
  expr : @rq.Expr,
  stage : StageState,
) -> Bool {
  let _ = self
  if stage.stage_computes.is_empty() {
    return false
  }
  let refs : Array[Int32] = []
  let seen : Map[Int32, Bool] = Map([])
  collect_expr_cids(expr, refs, seen)
  for cid in refs {
    if stage.stage_computes.contains(cid) {
      return true
    }
  }
  false
}

///|
/// Resolve a `cid` into a `SourceColInfo` if it comes from `stage`'s `FROM` source
/// (including wildcard-origin columns belonging to `stage.active_tref_ids`).
fn Planner::lookup_stage_source_col(
  self : Planner,
  stage : StageState,
  cid : Int32,
) -> SourceColInfo? {
  match stage.source_cols.get(cid) {
    Some(info) => Some(info)
    None =>
      match self.query.column_meta(cid) {
        Some(meta) =>
          match meta.origin {
            TableColumn(_, tref_id, col_name) if stage.active_tref_ids.contains(
                tref_id,
              ) &&
              !col_name.is_empty() =>
              Some({
                phys_name: col_name,
                skip_when_wildcard_selected: false,
                owner_tref_id: Some(tref_id),
              })
            _ => None
          }
        None => None
      }
  }
}

///|
/// Build an `ExprRenderCtx` for `stage` where all `source_cols` map to `Source(phys_name)`
/// and all `stage_computes` map to `Inline(comp.expr)`.
fn Planner::build_stage_expr_ctx(
  self : Planner,
  stage : StageState,
  extra_cids : Array[Int32],
  order_by_aliases : Map[String, Array[Int32]]?,
  order_by_has_wildcard : Bool,
) -> ExprRenderCtx {
  let bindings : Map[Int32, ColBinding] = Map([])
  for cid, info in stage.source_cols {
    bindings.set(cid, Source(info.phys_name))
  }
  for cid, comp in stage.stage_computes {
    bindings.set(cid, Inline(comp.expr))
  }
  // Ensure any wildcard-origin TableColumn referenced in `extra_cids` is bound too.
  for cid in extra_cids {
    if !bindings.contains(cid) {
      match self.lookup_stage_source_col(stage, cid) {
        Some(info) => bindings.set(cid, Source(info.phys_name))
        None => ()
      }
    }
  }
  // Also scan `query.columns` for any TableColumn belonging to `active_tref_ids`
  // so deeply nested inlined expressions always find their source columns.
  if !stage.active_tref_ids.is_empty() {
    for meta in self.query.columns {
      if !bindings.contains(meta.id) {
        match meta.origin {
          TableColumn(_, tref_id, col_name) if stage.active_tref_ids.contains(
              tref_id,
            ) &&
            !col_name.is_empty() => bindings.set(meta.id, Source(col_name))
          _ => ()
        }
      }
    }
  }
  {
    query: self.query,
    dialect: self.dialect,
    bindings,
    table_qualifier: Some(stage.table_qualifier),
    order_by_aliases,
    order_by_has_wildcard,
    expanding_cids: [],
    budget: self.budget,
  }
}

///|
/// Finalize the current `StageState` as a CTE `table_k` before transform `split_idx`,
/// and return the fresh outer `StageState` reading `FROM table_k`.
/// - When `open_downstream` is `false` (CLOSED): projects ONLY `live_cids` (no `*`, zero shadowing!).
/// - When `open_downstream` is `true` (OPEN `*`, only reached on `Take` split): projects ONLY `*`
///   inside the CTE (`WHERE`/`ORDER BY` inline computes) and defers `stage_computes` to the outer stage!
/// - Non-`Take` CTEs omit inner `ORDER BY` and carry `order_by` into the outer stage (with sort `cid`s live).
/// - `Take` CTEs emit inner `ORDER BY ... LIMIT` AND carry `order_by` into the outer stage to preserve order.
fn Planner::split_stage_into_cte(
  self : Planner,
  stage : StageState,
  transforms : Array[@rq.Transform],
  split_idx : Int32,
  open_downstream : Bool,
  span : @syntax.Span,
) -> Result[StageState, SqlError] {
  let cte_name = match self.alloc_cte_name(span) {
    Ok(n) => n
    Err(e) => return Err(e)
  }
  let q_cte = match quote_ident(cte_name, span) {
    Ok(q) => q
    Err(e) => return Err(e)
  }
  if open_downstream {
    // Open `*` split (after `Take`): inner CTE projects `*` ONLY; defer scalar computes to outer stage!
    let wc_cids : Array[Int32] = []
    for wc_cid, _ in stage.wildcard_cids {
      wc_cids.push(wc_cid)
      break
    }
    if wc_cids.is_empty() {
      // Fallback: find any wildcard cid in transforms if stage.wildcard_cids was empty
      for i in split_idx..<transforms.length() {
        match transforms[i] {
          Select(cids) => {
            for cid in cids {
              if self.is_wildcard_cid(cid) {
                wc_cids.push(cid)
                break
              }
            }
            break
          }
          _ => ()
        }
      }
    }
    if wc_cids.is_empty() {
      return Err(
        SqlError::new(
          InvalidIr,
          "expected wildcard column in open-schema CTE split",
          span,
        ),
      )
    }
    let (cte_select, _) = match
      self.render_stage_select(
        stage,
        wc_cids,
        stage.has_take,
        true,
        false,
        span,
      ) {
      Ok(pair) => pair
      Err(e) => return Err(e)
    }
    self.ctes.push({ name: cte_name, body: Select(cte_select), })
    // Outer stage reads `FROM table_k` and inherits all source columns, wildcards, deferred computes, and active sort!
    let next_source_cols : Map[Int32, SourceColInfo] = Map([])
    for cid, info in stage.source_cols {
      next_source_cols.set(cid, info)
    }
    let next_active_trefs : Map[Int32, Bool] = Map([])
    for id, v in stage.active_tref_ids {
      next_active_trefs.set(id, v)
    }
    let next_wcs : Map[Int32, Int32] = Map([])
    for cid, tid in stage.wildcard_cids {
      next_wcs.set(cid, tid)
    }
    let next_computes : Map[Int32, @rq.Compute] = Map([])
    for cid, comp in stage.stage_computes {
      next_computes.set(cid, comp)
    }
    return Ok({
      from_sql: q_cte,
      table_qualifier: q_cte,
      source_cols: next_source_cols,
      active_tref_ids: next_active_trefs,
      wildcard_cids: next_wcs,
      stage_computes: next_computes,
      wheres: [],
      order_by: stage.order_by.copy(),
      take: None,
      has_take: false,
    })
  }
  // Closed split: compute backward liveness including carried `order_by`!
  let live_cids = collect_live_cids(transforms, split_idx, stage.order_by)
  if live_cids.is_empty() {
    return Err(
      SqlError::new(
        InvalidIr,
        "no live columns remain across CTE split boundary",
        span,
      ),
    )
  }
  let (cte_select, pos_cols) = match
    self.render_stage_select(
      stage,
      live_cids,
      stage.has_take,
      true,
      false,
      span,
    ) {
    Ok(pair) => pair
    Err(e) => return Err(e)
  }
  self.ctes.push({ name: cte_name, body: Select(cte_select), })
  let next_source_cols : Map[Int32, SourceColInfo] = Map([])
  for i in 0..<live_cids.length() {
    let cid = live_cids[i]
    match pos_cols[i] {
      Some(pcol) =>
        next_source_cols.set(cid, {
          phys_name: pcol.phys_name,
          skip_when_wildcard_selected: false,
          owner_tref_id: None,
        })
      None =>
        return Err(
          SqlError::new(
            InvalidIr,
            "missing physical CTE column name for live cid \{cid}",
            span,
          ),
        )
    }
  }
  Ok({
    from_sql: q_cte,
    table_qualifier: q_cte,
    source_cols: next_source_cols,
    active_tref_ids: Map([]),
    wildcard_cids: Map([]),
    stage_computes: Map([]),
    wheres: [],
    order_by: stage.order_by.copy(),
    take: None,
    has_take: false,
  })
}

///|
/// Handle an intermediate non-final `Transform::Select(mid_cids)` by splitting a CTE.
fn Planner::split_intermediate_select(
  self : Planner,
  stage : StageState,
  mid_cids : Array[Int32],
  transforms : Array[@rq.Transform],
  sel_idx : Int32,
  span : @syntax.Span,
) -> Result[StageState, SqlError] {
  let mut mid_has_wc = false
  for cid in mid_cids {
    if self.is_wildcard_cid(cid) {
      mid_has_wc = true
      break
    }
  }
  let open_after = self.downstream_has_wildcard(transforms, sel_idx + 1)
  if mid_has_wc && open_after {
    // Open intermediate Select: split using open `*` CTE if Take is present, else project `*` and carry computes.
    if stage.has_take {
      return self.split_stage_into_cte(
        stage,
        transforms,
        sel_idx + 1,
        true,
        span,
      )
    }
    let cte_name = match self.alloc_cte_name(span) {
      Ok(n) => n
      Err(e) => return Err(e)
    }
    let q_cte = match quote_ident(cte_name, span) {
      Ok(q) => q
      Err(e) => return Err(e)
    }
    let wc_only : Array[Int32] = []
    for cid in mid_cids {
      if self.is_wildcard_cid(cid) {
        wc_only.push(cid)
        break
      }
    }
    let (cte_select, _) = match
      self.render_stage_select(stage, wc_only, false, true, false, span) {
      Ok(pair) => pair
      Err(e) => return Err(e)
    }
    self.ctes.push({ name: cte_name, body: Select(cte_select), })
    let next_computes : Map[Int32, @rq.Compute] = Map([])
    for cid in mid_cids {
      match stage.stage_computes.get(cid) {
        Some(c) => next_computes.set(cid, c)
        None => ()
      }
    }
    return Ok({
      from_sql: q_cte,
      table_qualifier: q_cte,
      source_cols: stage.source_cols,
      active_tref_ids: stage.active_tref_ids,
      wildcard_cids: stage.wildcard_cids,
      stage_computes: next_computes,
      wheres: [],
      order_by: stage.order_by.copy(),
      take: None,
      has_take: false,
    })
  }
  // Closed intermediate Select (or open intermediate followed by closed downstream):
  // project `mid_cids` plus any carried sort cids not already included.
  let proj_cids : Array[Int32] = []
  let seen : Map[Int32, Bool] = Map([])
  for cid in mid_cids {
    if !seen.contains(cid) {
      seen.set(cid, true)
      proj_cids.push(cid)
    }
  }
  for cs in stage.order_by {
    if !seen.contains(cs.column) {
      seen.set(cs.column, true)
      proj_cids.push(cs.column)
    }
  }
  let cte_name = match self.alloc_cte_name(span) {
    Ok(n) => n
    Err(e) => return Err(e)
  }
  let q_cte = match quote_ident(cte_name, span) {
    Ok(q) => q
    Err(e) => return Err(e)
  }
  let force_alias_extra = mid_has_wc && !open_after
  let (cte_select, pos_cols) = match
    self.render_stage_select(
      stage,
      proj_cids,
      stage.has_take,
      true,
      force_alias_extra,
      span,
    ) {
    Ok(pair) => pair
    Err(e) => return Err(e)
  }
  self.ctes.push({ name: cte_name, body: Select(cte_select), })
  let next_source_cols : Map[Int32, SourceColInfo] = Map([])
  let next_active_trefs : Map[Int32, Bool] = Map([])
  let next_wcs : Map[Int32, Int32] = Map([])
  if mid_has_wc {
    for id, v in stage.active_tref_ids {
      next_active_trefs.set(id, v)
    }
    for cid, tid in stage.wildcard_cids {
      next_wcs.set(cid, tid)
    }
  }
  for i in 0..<proj_cids.length() {
    let cid = proj_cids[i]
    match pos_cols[i] {
      Some(pcol) =>
        next_source_cols.set(cid, {
          phys_name: pcol.phys_name,
          skip_when_wildcard_selected: false,
          owner_tref_id: None,
        })
      None => ()
    }
  }
  Ok({
    from_sql: q_cte,
    table_qualifier: q_cte,
    source_cols: next_source_cols,
    active_tref_ids: next_active_trefs,
    wildcard_cids: next_wcs,
    stage_computes: Map([]),
    wheres: [],
    order_by: stage.order_by.copy(),
    take: None,
    has_take: false,
  })
}

///|
/// Render a single stage (`SELECT` / `FROM` / `WHERE` / `ORDER BY` / `LIMIT`),
/// enforcing:
/// - `TableDecl` wildcard deduplication (skipping unmodified columns already covered by `*`)
/// - Unique non-empty CTE column names (`_expr_N` for anonymous or colliding columns)
/// - `ORDER BY` alias-capture protection (qualifying source columns colliding with `SELECT` aliases)
/// - Proper parenthesization when `AND`-joining multiple `WHERE` predicates.
fn Planner::render_stage_select(
  self : Planner,
  stage : StageState,
  select_cids : Array[Int32],
  emit_order_by : Bool,
  is_cte : Bool,
  force_alias_extra_singles : Bool,
  span : @syntax.Span,
) -> Result[(SqlSelect, Array[CtePosCol?]), SqlError] {
  // Determine which owning `TableRef.id`s have a `Wildcard` selected in `select_cids`.
  let selected_wc_trefs : Map[Int32, Bool] = Map([])
  let mut select_has_wildcard = false
  for cid in select_cids {
    if self.is_wildcard_cid(cid) {
      select_has_wildcard = true
      match stage.wildcard_cids.get(cid) {
        Some(tid) => selected_wc_trefs.set(tid, true)
        None =>
          match self.query.column_meta(cid) {
            Some(meta) =>
              match meta.origin {
                TableWildcard(_, tref_id) =>
                  selected_wc_trefs.set(tref_id, true)
                _ => ()
              }
            None => ()
          }
      }
    }
  }
  let base_ctx = self.build_stage_expr_ctx(stage, select_cids, None, false)
  let items : Array[SqlSelectItem] = []
  let pos_cols : Array[CtePosCol?] = []
  let used_cte_names : Map[String, Bool] = Map([])
  // Pre-collect all real column names referenced in `query.columns` (case-insensitive)
  // so synthesized internal aliases (`_expr_N`) never collide with existing base-table columns.
  let reserved_internal_names : Map[String, Bool] = Map([])
  if is_cte {
    for col_meta in self.query.columns {
      match col_meta.name {
        Some(n) if !n.is_empty() =>
          reserved_internal_names.set(ascii_to_lower(n), true)
        _ => ()
      }
      match col_meta.origin {
        TableColumn(_, _, cname) if !cname.is_empty() =>
          reserved_internal_names.set(ascii_to_lower(cname), true)
        _ => ()
      }
    }
  }
  // Track `SELECT` output aliases for `ORDER BY` alias-capture detection and safe alias reuse.
  let select_alias_map : Map[String, Array[Int32]] = Map([])
  let cid_to_output_alias : Map[Int32, String] = Map([])
  let record_output_alias = fn(alias_name : String, cid : Int32) -> Unit {
    let key = ascii_to_lower(alias_name)
    match select_alias_map.get(key) {
      Some(arr) => arr.push(cid)
      None => select_alias_map.set(key, [cid])
    }
    if !cid_to_output_alias.contains(cid) {
      cid_to_output_alias.set(cid, alias_name)
    }
  }
  for cid in select_cids {
    let meta = match self.require_column_meta(cid, span) {
      Ok(m) => m
      Err(e) => return Err(e)
    }
    if self.is_wildcard_cid(cid) {
      // Validate wildcard is actually in scope of this stage.
      let wc_in_scope = stage.wildcard_cids.contains(cid) ||
        (match meta.origin {
          TableWildcard(_, tref_id) => stage.active_tref_ids.contains(tref_id)
          _ => false
        })
      if !wc_in_scope {
        return Err(
          SqlError::new(
            InvalidIr,
            "wildcard cid \{cid} is not in scope in the current SQL stage",
            meta.span,
          ),
        )
      }
      items.push(Wildcard)
      pos_cols.push(None)
      continue
    }
    // Check if `cid` is a scalar `Compute` in this stage.
    match stage.stage_computes.get(cid) {
      Some(comp) => {
        let rendered = match render_expr(comp.expr, base_ctx) {
          Ok(r) => r
          Err(e) => return Err(e)
        }
        let target_name : String? = if is_cte {
          if force_alias_extra_singles && select_has_wildcard {
            Some(
              self.alloc_internal_col_name(
                used_cte_names, reserved_internal_names,
              ),
            )
          } else {
            match comp.name {
              Some(n) if !n.is_empty() &&
                !used_cte_names.contains(ascii_to_lower(n)) => {
                used_cte_names.set(ascii_to_lower(n), true)
                Some(n)
              }
              _ =>
                Some(
                  self.alloc_internal_col_name(
                    used_cte_names, reserved_internal_names,
                  ),
                )
            }
          }
        } else {
          comp.name
        }
        match target_name {
          Some(out_name) => {
            let q_alias = match quote_ident(out_name, comp.span) {
              Ok(q) => q
              Err(e) => return Err(e)
            }
            // Omit redundant `AS` if `comp.expr` is a direct `ColumnRef` rendering identically.
            let is_redundant_alias = match comp.expr.kind {
              ColumnRef(_) => rendered.sql == q_alias
              _ => false
            }
            if is_redundant_alias {
              items.push(Expr(rendered.sql, None))
            } else {
              items.push(Expr(rendered.sql, Some(q_alias)))
            }
            record_output_alias(out_name, cid)
            pos_cols.push(
              Some({
                phys_name: out_name,
                projected_with_wildcard_same_name: select_has_wildcard &&
                !force_alias_extra_singles,
              }),
            )
          }
          None => {
            items.push(Expr(rendered.sql, None))
            pos_cols.push(None)
          }
        }
        continue
      }
      None => ()
    }
    // Otherwise `cid` must be a concrete source column exposed by `stage`.
    let src_info = match self.lookup_stage_source_col(stage, cid) {
      Some(info) => info
      None =>
        return Err(
          SqlError::new(
            InvalidIr,
            "selected column cid \{cid} is not in scope in the current SQL stage",
            meta.span,
          ),
        )
    }
    // B1(c) & B4(a) deduplication: skip unmodified CTE column already covered by the same `tref`'s `*`.
    if (!is_cte || !force_alias_extra_singles) &&
      src_info.skip_when_wildcard_selected {
      let same_tref_wc = match src_info.owner_tref_id {
        Some(tid) => selected_wc_trefs.contains(tid)
        None => false
      }
      let unrenamed = match meta.name {
        Some(n) => n == src_info.phys_name
        None => false
      }
      if same_tref_wc && unrenamed {
        pos_cols.push(
          Some({
            phys_name: src_info.phys_name,
            projected_with_wildcard_same_name: true,
          }),
        )
        continue
      }
    }
    let q_phys = match quote_ident(src_info.phys_name, meta.span) {
      Ok(q) => q
      Err(e) => return Err(e)
    }
    let desired_name : String? = if is_cte {
      if force_alias_extra_singles && select_has_wildcard {
        Some(
          self.alloc_internal_col_name(used_cte_names, reserved_internal_names),
        )
      } else {
        let preferred = match meta.name {
          Some(n) if !n.is_empty() => n
          _ => src_info.phys_name
        }
        if !preferred.is_empty() &&
          !used_cte_names.contains(ascii_to_lower(preferred)) {
          used_cte_names.set(ascii_to_lower(preferred), true)
          Some(preferred)
        } else {
          Some(
            self.alloc_internal_col_name(
              used_cte_names, reserved_internal_names,
            ),
          )
        }
      }
    } else {
      meta.name
    }
    match desired_name {
      Some(out_name) => {
        let q_out = match quote_ident(out_name, meta.span) {
          Ok(q) => q
          Err(e) => return Err(e)
        }
        if out_name == src_info.phys_name {
          items.push(Expr(q_phys, None))
        } else {
          items.push(Expr(q_phys, Some(q_out)))
        }
        record_output_alias(out_name, cid)
        pos_cols.push(
          Some({
            phys_name: out_name,
            projected_with_wildcard_same_name: select_has_wildcard &&
            !force_alias_extra_singles,
          }),
        )
      }
      None => {
        items.push(Expr(q_phys, None))
        record_output_alias(src_info.phys_name, cid)
        pos_cols.push(
          Some({
            phys_name: src_info.phys_name,
            projected_with_wildcard_same_name: select_has_wildcard &&
            !force_alias_extra_singles,
          }),
        )
      }
    }
  }
  if items.is_empty() {
    return Err(
      SqlError::new(
        InvalidIr,
        "SELECT projection resolved to an empty column list",
        span,
      ),
    )
  }
  // Render `WHERE` predicates (wrapping any predicate with `prec < PREC_AND` when multiple exist).
  let where_sqls : Array[String] = []
  let multiple_wheres = stage.wheres.length() > 1
  for pred in stage.wheres {
    let r = match render_expr(pred, base_ctx) {
      Ok(v) => v
      Err(e) => return Err(e)
    }
    let w_sql = if multiple_wheres && r.prec < PREC_AND {
      "(" + r.sql + ")"
    } else {
      r.sql
    }
    where_sqls.push(w_sql)
  }
  // Render `ORDER BY` with full Alias Capture protection (B2).
  let order_items : Array[SqlOrderItem] = []
  if emit_order_by && !stage.order_by.is_empty() {
    let sort_cids : Array[Int32] = []
    for cs in stage.order_by {
      sort_cids.push(cs.column)
    }
    let order_ctx = self.build_stage_expr_ctx(
      stage,
      sort_cids,
      Some(select_alias_map),
      select_has_wildcard,
    )
    for cs in stage.order_by {
      let meta = match self.require_column_meta(cs.column, span) {
        Ok(m) => m
        Err(e) => return Err(e)
      }
      // Safe output-alias reuse: ONLY when `!select_has_wildcard` AND `cs.column` is the unique
      // owner of that `SELECT` output alias.
      let mut used_alias : String? = None
      if !select_has_wildcard {
        match cid_to_output_alias.get(cs.column) {
          Some(out_alias) => {
            let key = ascii_to_lower(out_alias)
            match select_alias_map.get(key) {
              Some(owners) => {
                let mut all_same = !owners.is_empty()
                for owner in owners {
                  if owner != cs.column {
                    all_same = false
                    break
                  }
                }
                if all_same {
                  match quote_ident(out_alias, meta.span) {
                    Ok(q) => used_alias = Some(q)
                    Err(e) => return Err(e)
                  }
                }
              }
              None => ()
            }
          }
          None => ()
        }
      }
      let sort_sql = match used_alias {
        Some(q) => q
        None => {
          let r = match
            render_expr(
              { kind: ColumnRef(cs.column), span: meta.span, },
              order_ctx,
            ) {
            Ok(v) => v
            Err(e) => return Err(e)
          }
          r.sql
        }
      }
      order_items.push({ sql: sort_sql, direction: cs.direction, })
    }
  }
  let limit_sql : String? = match stage.take {
    Some(clause) => render_limit_clause(clause, self.dialect)
    None => None
  }
  Ok(
    (
      {
        items,
        from: Some(stage.from_sql),
        wheres: where_sqls,
        order_by: order_items,
        limit: limit_sql,
      },
      pos_cols,
    ),
  )
}
