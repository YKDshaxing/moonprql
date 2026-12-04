///|
/// A single item in a planned SQL `SELECT` projection list.
priv enum SqlSelectItem {
  Wildcard
  /// Table-qualified wildcard (`q_alias.*`) emitted in multi-table `JOIN` stages.
  TableWildcard(String)
  /// `(rendered_expr_sql, optional_quoted_alias)`
  Expr(String, String?)
}

///|
/// A single `JOIN` clause in a planned SQL `SELECT` statement.
priv struct SqlJoin {
  side : @rq.JoinSide
  table_sql : String
  on_sql : String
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
  joins : Array[SqlJoin]
  wheres : Array[String]
  group_by : Array[String]
  havings : Array[String]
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
/// Metadata about a concrete column provided by the current stage's `FROM`/`JOIN` sources.
priv struct SourceColInfo {
  phys_name : String
  /// Pre-quoted SQL table/CTE qualifier (`e`, `d`, `employees`, `table_0`) for `qual.col`.
  table_qualifier : String
  /// True if this column came from a `TableDecl` CTE that already projects it under
  /// its own name alongside `*` (so selecting both `*` and this unmodified column skips duplication).
  skip_when_wildcard_selected : Bool
  /// Owning `TableRef.id` (for wildcard deduplication check).
  owner_tref_id : Int32?
}

///|
/// Mutable planner state for one SQL stage between CTE split boundaries.
priv struct StageState {
  /// Pre-quoted `FROM` target (table path or CTE name, with optional `AS q_alias`).
  from_sql : String
  /// `JOIN` clauses accumulated in this stage.
  joins : Array[SqlJoin]
  /// Lowercased raw stage table aliases already allocated in this stage (case-insensitive dedup).
  used_stage_aliases : Map[String, Bool]
  /// Active `TableRef.id` values -> pre-quoted stage table qualifier (`e`, `d`, `table_0`).
  active_tref_quals : Map[Int32, String]
  /// Transitive map from inlined `let` `TableRef.id` -> underlying target `TableRef.id`.
  inlined_tref_map : Map[Int32, Int32]
  /// Outer `TableRef` column IDs remapped when inlining `let` `TableDecl`s (excluded from base-table shadowing checks).
  inlined_remapped_cids : Map[Int32, Bool]
  /// Explicit `cid` -> `SourceColInfo` mappings exposed by `FROM`/`JOIN` sources.
  source_cols : Map[Int32, SourceColInfo]
  /// `cid`s representing wildcards exposed by `FROM`/`JOIN` sources, mapped to their owning `TableRef.id`.
  wildcard_cids : Map[Int32, Int32]
  /// Pre-aggregate scalar `Compute`s defined in (or deferred into) this stage.
  stage_computes : Map[Int32, @rq.Compute]
  /// Atomic window `Compute`s (`window: Some(_)`) defined in this stage.
  window_computes : Map[Int32, @rq.Compute]
  /// Pre-aggregate `WHERE` predicates accumulated in this stage.
  wheres : Array[@rq.Expr]
  /// True once `Transform::Aggregate` has been applied in this stage.
  mut has_aggregate : Bool
  /// Grouping key `cid`s for `GROUP BY` (empty for 0-key global aggregate or non-aggregate).
  mut group_by : Array[Int32]
  /// Aggregate `Compute`s (`is_aggregation == true`) belonging to this stage's `Aggregate`.
  agg_computes : Map[Int32, @rq.Compute]
  /// Post-aggregate scalar `Compute`s defined after `Aggregate` in this stage.
  post_agg_computes : Map[Int32, @rq.Compute]
  /// `HAVING` predicates accumulated after a keyed `GROUP BY` `Aggregate` in this stage.
  havings : Array[@rq.Expr]
  /// Active `ORDER BY` carried in this stage.
  mut order_by : Array[@rq.ColumnSort]
  /// Active `LIMIT` / `OFFSET` clause if a non-no-op `Take` has been applied.
  mut take : LimitClause?
  /// True once a non-no-op `Take` has been applied in this stage.
  mut has_take : Bool
}

///|
/// Unified constructor resetting all per-stage SQL fields when opening a fresh stage
/// reading `FROM <cte_name>` across a CTE split boundary (Rec 2).
fn StageState::new_from_cte(
  cte_name : String,
  q_cte : String,
  source_cols : Map[Int32, SourceColInfo],
  active_tref_quals : Map[Int32, String],
  inlined_tref_map : Map[Int32, Int32],
  inlined_remapped_cids : Map[Int32, Bool],
  wildcard_cids : Map[Int32, Int32],
  stage_computes : Map[Int32, @rq.Compute],
  order_by : Array[@rq.ColumnSort],
) -> StageState {
  let used_aliases : Map[String, Bool] = Map([])
  used_aliases.set(ascii_to_lower(cte_name), true)
  {
    from_sql: q_cte,
    joins: [],
    used_stage_aliases: used_aliases,
    active_tref_quals,
    inlined_tref_map,
    inlined_remapped_cids,
    source_cols,
    wildcard_cids,
    stage_computes,
    window_computes: Map([]),
    wheres: [],
    has_aggregate: false,
    group_by: [],
    agg_computes: Map([]),
    post_agg_computes: Map([]),
    havings: [],
    order_by,
    take: None,
    has_take: false,
  }
}

///|
/// Follow transitive `inlined_tref_map` hops from an inlined `let` `TableRef.id`
/// to its underlying active `TableRef.id` (guarded against malformed cycles).
fn resolve_inlined_tref_id(
  tref_id : Int32,
  inlined_tref_map : Map[Int32, Int32],
) -> Int32 {
  if inlined_tref_map.is_empty() {
    return tref_id
  }
  let mut cur = tref_id
  let max_hops : Int32 = inlined_tref_map.length() + 1
  for _ in 0..<max_hops {
    match inlined_tref_map.get(cur) {
      Some(next) if next != cur => cur = next
      _ => break
    }
  }
  cur
}

///|
/// Allocate a case-insensitively unique SQL table alias for the current stage (B3d).
/// Appends `_1`, `_2`, ... to the unquoted raw alias before `quote_ident` so reserved
/// keywords become `order_1` rather than `"order"_1`.
fn alloc_stage_alias(
  used : Map[String, Bool],
  preferred_raw : String,
  span : @syntax.Span,
) -> Result[(String, String), SqlError] {
  let base = if preferred_raw.is_empty() { "t" } else { preferred_raw }
  let lower_base = ascii_to_lower(base)
  let raw_alias = if !used.contains(lower_base) {
    used.set(lower_base, true)
    base
  } else {
    let mut suffix : Int32 = 1
    let mut chosen = base + "_1"
    while true {
      let cand = base + "_" + suffix.to_string()
      let lower_cand = ascii_to_lower(cand)
      if !used.contains(lower_cand) {
        used.set(lower_cand, true)
        chosen = cand
        break
      }
      suffix += 1
    }
    chosen
  }
  match quote_ident(raw_alias, span) {
    Ok(q) => Ok((raw_alias, q))
    Err(e) => Err(e)
  }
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
  /// Monotonically decreasing negative synthetic column IDs (`-1`, `-2`, ...) for internal rank columns.
  mut next_synth_cid : Int32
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
    next_synth_cid: -1,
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
/// Allocate a fresh negative synthetic column id (`-1`, `-2`, ...) for internal CTE rank projections.
fn Planner::alloc_synth_cid(self : Planner) -> Int32 {
  let cid = self.next_synth_cid
  self.next_synth_cid -= 1
  cid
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
          "recursive `loop` relation is not supported yet in SQL backend",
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
          joins: [],
          wheres: [],
          group_by: [],
          havings: [],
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
    qualify_source_cols: false,
    allow_aggregates: false,
    allow_windows: false,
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
    selects.push({
      items,
      from: None,
      joins: [],
      wheres: [],
      group_by: [],
      havings: [],
      order_by: [],
      limit: None,
    })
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
    qualify_source_cols: false,
    allow_aggregates: false,
    allow_windows: false,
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
        if comp.is_aggregation && comp.window is Some(_) {
          return Err(
            SqlError::new(
              InvalidIr,
              "compute cid \{comp.id} cannot be both an aggregation and a window computation",
              comp.span,
            ),
          )
        }
        match comp.window {
          Some(win) => {
            for pcid in win.partition {
              match self.require_column_meta(pcid, comp.span) {
                Ok(_) => ()
                Err(e) => return Err(e)
              }
            }
            for cs in win.sort {
              match self.require_column_meta(cs.column, comp.span) {
                Ok(_) => ()
                Err(e) => return Err(e)
              }
            }
          }
          None => ()
        }
      }
      Aggregate(part_cids, agg_cids) => {
        if part_cids.is_empty() && agg_cids.is_empty() {
          return Err(
            SqlError::new(
              InvalidIr,
              "`Aggregate` transform cannot have both empty partition and empty aggregate columns",
              span,
            ),
          )
        }
        for cid in part_cids {
          match self.require_column_meta(cid, span) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
        }
        for cid in agg_cids {
          match self.require_column_meta(cid, span) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
        }
      }
      Join(_, right_tref, _, jspan) =>
        match self.require_table_decl(right_tref.source, jspan) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
      SetOp(_, _, _, sspan) =>
        return Err(
          SqlError::new(
            UnsupportedTransform,
            "set operations (`append`/`remove`/`intersect`) are not supported yet in SQL backend",
            sspan,
          ),
        )
      Take(take) => {
        for pcid in take.partition {
          match self.require_column_meta(pcid, span) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
        }
        for cs in take.sort {
          match self.require_column_meta(cs.column, span) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
        }
        if !take.partition.is_empty() && take.sort.is_empty() {
          return Err(
            SqlError::new(
              UnsupportedFeature,
              "partitioned `take` without an explicit `sort` is not supported in SQL backend",
              span,
              hint="add `sort ...` inside `group` before `take` (e.g. `group dept (sort -salary | take 2)`)",
            ),
          )
        }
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
/// Check whether the next `Select` at or after `from_idx` selects any wildcard `cid`
/// belonging to `tref` (used to detect closed vs open consumption of a specific table).
fn Planner::downstream_selects_tref_wildcard(
  self : Planner,
  transforms : Array[@rq.Transform],
  from_idx : Int32,
  tref : @rq.TableRef,
) -> Bool {
  let wc_cids : Map[Int32, Bool] = Map([])
  for pair in tref.columns {
    match pair {
      (Wildcard, cid) => wc_cids.set(cid, true)
      _ => ()
    }
  }
  for i in from_idx..<transforms.length() {
    match transforms[i] {
      Select(cids) => {
        for cid in cids {
          if wc_cids.contains(cid) {
            return true
          }
          match self.query.column_meta(cid) {
            Some(meta) =>
              match meta.origin {
                TableWildcard(_, tid) if tid == tref.id => return true
                _ => ()
              }
            None => ()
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
/// plus any `carried_sort` propagated across a CTE split (B2).
/// Excludes `Compute`s defined at `>= from_idx` AND right-hand `Join` columns introduced
/// at `>= from_idx`, while scanning `Join.cond` and `Aggregate(part_cids, agg_cids)`.
/// Orders `Select` output `cid`s first (preserving natural projection order), then remaining live `cid`s.
fn Planner::collect_live_cids(
  self : Planner,
  transforms : Array[@rq.Transform],
  from_idx : Int32,
  carried_sort : Array[@rq.ColumnSort],
) -> Array[Int32] {
  let defined_after : Map[Int32, Bool] = Map([])
  let right_tref_ids : Map[Int32, Bool] = Map([])
  for i in from_idx..<transforms.length() {
    match transforms[i] {
      Compute(comp) => defined_after.set(comp.id, true)
      Join(_, right_tref, _, _) => {
        right_tref_ids.set(right_tref.id, true)
        for pair in right_tref.columns {
          let (_, cid) = pair
          defined_after.set(cid, true)
        }
      }
      _ => ()
    }
  }
  if !right_tref_ids.is_empty() {
    for meta in self.query.columns {
      match meta.origin {
        TableColumn(_, tref_id, _) | TableWildcard(_, tref_id) if right_tref_ids.contains(
            tref_id,
          ) => defined_after.set(meta.id, true)
        _ => ()
      }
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
        match comp.window {
          Some(win) => {
            for pcid in win.partition {
              add_if_live(pcid)
            }
            for cs in win.sort {
              add_if_live(cs.column)
            }
            match win.frame {
              Some(wf) => {
                match wf.start {
                  Some(se) => {
                    let srefs : Array[Int32] = []
                    let sseen : Map[Int32, Bool] = Map([])
                    collect_expr_cids(se, srefs, sseen)
                    for cid in srefs {
                      add_if_live(cid)
                    }
                  }
                  None => ()
                }
                match wf.end {
                  Some(ee) => {
                    let erefs : Array[Int32] = []
                    let eseen : Map[Int32, Bool] = Map([])
                    collect_expr_cids(ee, erefs, eseen)
                    for cid in erefs {
                      add_if_live(cid)
                    }
                  }
                  None => ()
                }
              }
              None => ()
            }
          }
          None => ()
        }
      }
      Join(_, _, cond, _) => {
        let refs : Array[Int32] = []
        let rseen : Map[Int32, Bool] = Map([])
        collect_expr_cids(cond, refs, rseen)
        for cid in refs {
          add_if_live(cid)
        }
      }
      Aggregate(part_cids, agg_cids) => {
        for cid in part_cids {
          add_if_live(cid)
        }
        for cid in agg_cids {
          add_if_live(cid)
        }
      }
      Sort(sorts) =>
        for cs in sorts {
          add_if_live(cs.column)
        }
      Take(take) => {
        for pcid in take.partition {
          add_if_live(pcid)
        }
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
fn remap_cid_array(
  cids : Array[Int32],
  remap : Map[Int32, Int32],
) -> Array[Int32] {
  let out : Array[Int32] = []
  for cid in cids {
    match remap.get(cid) {
      Some(m) => out.push(m)
      None => out.push(cid)
    }
  }
  out
}

///|
fn remap_window(win : @rq.Window, remap : Map[Int32, Int32]) -> @rq.Window {
  let next_frame : @rq.WindowFrame? = match win.frame {
    Some(wf) =>
      Some({
        kind: wf.kind,
        start: match wf.start {
          Some(s) => Some(remap_expr(s, remap))
          None => None
        },
        end: match wf.end {
          Some(e) => Some(remap_expr(e, remap))
          None => None
        },
      })
    None => None
  }
  {
    frame: next_frame,
    partition: remap_cid_array(win.partition, remap),
    sort: remap_sorts(win.sort, remap),
  }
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
        window: match comp.window {
          Some(w) => Some(remap_window(w, remap))
          None => None
        },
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
        partition: remap_cid_array(take.partition, remap),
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
    Join(side, right_tref, cond, jspan) =>
      Join(side, right_tref, remap_expr(cond, remap), jspan)
    Aggregate(part_cids, agg_cids) => {
      let next_part : Array[Int32] = []
      for cid in part_cids {
        match remap.get(cid) {
          Some(m) => next_part.push(m)
          None => next_part.push(cid)
        }
      }
      let next_agg : Array[Int32] = []
      for cid in agg_cids {
        match remap.get(cid) {
          Some(m) => next_agg.push(m)
          None => next_agg.push(cid)
        }
      }
      Aggregate(next_part, next_agg)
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
            match comp.window {
              Some(win) => {
                for pcid in win.partition {
                  if cid_shadows_extra(pcid) {
                    return true
                  }
                }
                for cs in win.sort {
                  if cid_shadows_extra(cs.column) {
                    return true
                  }
                }
              }
              None => ()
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
          Take(take) => {
            for pcid in take.partition {
              if cid_shadows_extra(pcid) {
                return true
              }
            }
            for cs in take.sort {
              if cid_shadows_extra(cs.column) {
                return true
              }
            }
          }
          Join(_, _, cond, _) => {
            let refs : Array[Int32] = []
            let seen : Map[Int32, Bool] = Map([])
            collect_expr_cids(cond, refs, seen)
            for rcid in refs {
              if cid_shadows_extra(rcid) {
                return true
              }
            }
          }
          Aggregate(part_cids, agg_cids) => {
            for rcid in part_cids {
              if cid_shadows_extra(rcid) {
                return true
              }
            }
            for rcid in agg_cids {
              if cid_shadows_extra(rcid) {
                return true
              }
            }
          }
          _ => ()
        }
      }
    _ => ()
  }
  // Check whether the outer pipeline references any of the extra Single cids in Filter / Sort / Compute / Join / Aggregate.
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
        match comp.window {
          Some(win) => {
            for pcid in win.partition {
              if extra_single_cids.contains(pcid) {
                return true
              }
            }
            for cs in win.sort {
              if extra_single_cids.contains(cs.column) {
                return true
              }
            }
          }
          None => ()
        }
      }
      Sort(sorts) =>
        for cs in sorts {
          if extra_single_cids.contains(cs.column) {
            return true
          }
        }
      Take(take) => {
        for pcid in take.partition {
          if extra_single_cids.contains(pcid) {
            return true
          }
        }
        for cs in take.sort {
          if extra_single_cids.contains(cs.column) {
            return true
          }
        }
      }
      Join(_, _, cond, _) => {
        let refs : Array[Int32] = []
        let seen : Map[Int32, Bool] = Map([])
        collect_expr_cids(cond, refs, seen)
        for cid in refs {
          if extra_single_cids.contains(cid) {
            return true
          }
        }
      }
      Aggregate(part_cids, agg_cids) => {
        for cid in part_cids {
          if extra_single_cids.contains(cid) {
            return true
          }
        }
        for cid in agg_cids {
          if extra_single_cids.contains(cid) {
            return true
          }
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
      let mut saw_aggregate = false
      let last_idx = trs.length() - 1
      for i in 1..<last_idx {
        match trs[i] {
          Sort(_) => {
            has_active_sort = true
            stage_has_take = false
          }
          Take(take) =>
            if !take.partition.is_empty() {
              // Partitioned `take` uses internal `ROW_NUMBER() OVER (... ORDER BY take.sort)`
              // + outer `WHERE` (not `LIMIT`), so `take.sort` does NOT set `has_active_sort`,
              // and any prior stage `LIMIT` is closed by the CTE boundary.
              stage_has_take = false
            } else {
              if !take.sort.is_empty() {
                has_active_sort = true
              }
              match eval_take_clause(take, decl.relation.span) {
                Ok(NoOp) => ()
                _ => stage_has_take = true
              }
            }
          Aggregate(_, _) => {
            has_active_sort = false
            stage_has_take = false
            saw_aggregate = true
          }
          Join(_, _, _, _) => if stage_has_take { stage_has_take = false }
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
      if !has_active_sort && !stage_has_take && !saw_aggregate {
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
          "recursive `loop` table is not supported yet in SQL backend",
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
          joins: [],
          wheres: [],
          group_by: [],
          havings: [],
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
  // 2. the consumer is open on `tref`'s wildcard and materializing the CTE would cause shadowing or `_expr_N` leakage.
  let mut transforms = raw_transforms
  let inlined_tref_map : Map[Int32, Int32] = Map([])
  let inlined_remapped_cids : Map[Int32, Bool] = Map([])
  let inlined_decls : Array[Int32] = []
  let mut inline_steps : Int32 = 0
  while true {
    guard transforms[0] is From(tref) else { break }
    let decl = match self.require_table_decl(tref.source, span) {
      Ok(d) => d
      Err(e) => return Err(e)
    }
    let consumer_is_open = self.downstream_selects_tref_wildcard(
      transforms, 1, tref,
    )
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
      let remap : Map[Int32, Int32] = Map([])
      let mut mapped_wc_target : Int32? = None
      let mut multi_wc_targets = false
      for i in 0..<inner_sel_cids.length() {
        let (rel_col, outer_cid) = tref.columns[i]
        let inner_cid = inner_sel_cids[i]
        remap.set(outer_cid, inner_cid)
        inlined_remapped_cids.set(outer_cid, true)
        match rel_col {
          Wildcard =>
            match self.query.column_meta(inner_cid) {
              Some(meta) =>
                match meta.origin {
                  TableWildcard(_, inner_tref_id) =>
                    match mapped_wc_target {
                      None => mapped_wc_target = Some(inner_tref_id)
                      Some(prev) if prev == inner_tref_id => ()
                      Some(_) => multi_wc_targets = true
                    }
                  _ => ()
                }
              None => ()
            }
          Single(_) => ()
        }
      }
      if !multi_wc_targets {
        match mapped_wc_target {
          Some(target_tref_id) if target_tref_id != tref.id =>
            inlined_tref_map.set(tref.id, target_tref_id)
          _ => ()
        }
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
  let consumer_is_closed = !self.downstream_selects_tref_wildcard(
    transforms, 1, initial_tref,
  )
  let stage = match
    self.init_stage_from_tref(
      initial_tref, initial_decl, consumer_is_closed, inlined_tref_map, inlined_remapped_cids,
      span,
    ) {
    Ok(s) => s
    Err(e) => return Err(e)
  }
  // Walk intermediate transforms 1 ..< transforms.length() - 1.
  let mut cur = stage
  let pending_agg_computes : Array[@rq.Compute] = []
  let mut pending_agg_start_idx : Int32 = -1
  let ensure_no_pending_agg = fn(sp : @syntax.Span) -> Result[Unit, SqlError] {
    if !pending_agg_computes.is_empty() {
      return Err(
        SqlError::new(
          InvalidIr,
          "aggregate `Compute(is_aggregation: true)` must be immediately followed by `Transform::Aggregate`",
          sp,
        ),
      )
    }
    Ok(())
  }
  let last_idx = transforms.length() - 1
  for i in 1..<last_idx {
    let tr = transforms[i]
    match tr {
      Compute(comp) => {
        if comp.is_aggregation {
          if comp.window is Some(_) {
            return Err(
              SqlError::new(
                InvalidIr,
                "compute cid \{comp.id} cannot be both an aggregation and a window computation",
                comp.span,
              ),
            )
          }
          if pending_agg_computes.is_empty() {
            pending_agg_start_idx = i
          }
          pending_agg_computes.push(comp)
          continue
        }
        match ensure_no_pending_agg(comp.span) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
        let open_after = self.stage_has_live_wildcard_before(
          transforms,
          i,
          cur.order_by,
        )
        match comp.window {
          Some(win) => {
            let need_split = cur.has_take ||
              cur.has_aggregate ||
              window_compute_depends_on_window(cur, comp, win)
            if need_split {
              cur = match
                self.split_stage_into_cte(
                  cur, transforms, i, open_after, true, span,
                ) {
                Ok(next) => next
                Err(e) => return Err(e)
              }
            }
            cur.window_computes.set(comp.id, comp)
          }
          None =>
            if !cur.has_aggregate {
              if cur.has_take {
                cur = match
                  self.split_stage_into_cte(
                    cur, transforms, i, open_after, true, span,
                  ) {
                  Ok(next) => next
                  Err(e) => return Err(e)
                }
              } else if !open_after &&
                (
                  self.expr_uses_stage_compute(comp.expr, cur) ||
                  self.expr_uses_named_window_compute(comp.expr, cur)
                ) {
                cur = match
                  self.split_stage_into_cte(
                    cur, transforms, i, false, true, span,
                  ) {
                  Ok(next) => next
                  Err(e) => return Err(e)
                }
              }
              cur.stage_computes.set(comp.id, comp)
              // Post-aggregate scalar `Compute` (e.g. `derive` / `select` after `aggregate`).
            } else if cur.has_take {
              cur = match
                self.split_stage_into_cte(
                  cur, transforms, i, open_after, true, span,
                ) {
                Ok(next) => next
                Err(e) => return Err(e)
              }
              cur.stage_computes.set(comp.id, comp)
            } else if !open_after &&
              self.expr_uses_post_agg_compute(comp.expr, cur) {
              cur = match
                self.split_stage_into_cte(cur, transforms, i, false, true, span) {
                Ok(next) => next
                Err(e) => return Err(e)
              }
              cur.stage_computes.set(comp.id, comp)
            } else {
              cur.post_agg_computes.set(comp.id, comp)
            }
        }
      }
      Aggregate(partition_cids, agg_cids) => {
        if partition_cids.is_empty() && agg_cids.is_empty() {
          return Err(
            SqlError::new(
              InvalidIr,
              "`Aggregate` transform cannot have both empty partition and empty aggregate columns",
              span,
            ),
          )
        }
        if agg_cids.length() != pending_agg_computes.length() {
          return Err(
            SqlError::new(
              InvalidIr,
              "`Aggregate` column count (\{agg_cids.length()}) does not match preceding aggregate `Compute` count (\{pending_agg_computes.length()})",
              span,
            ),
          )
        }
        let pending_by_id : Map[Int32, @rq.Compute] = Map([])
        for comp in pending_agg_computes {
          if pending_by_id.contains(comp.id) {
            return Err(
              SqlError::new(
                InvalidIr,
                "duplicate aggregate `Compute` id \{comp.id} before `Aggregate`",
                comp.span,
              ),
            )
          }
          pending_by_id.set(comp.id, comp)
        }
        let seen_agg_cids : Map[Int32, Bool] = Map([])
        for acid in agg_cids {
          if !pending_by_id.contains(acid) || seen_agg_cids.contains(acid) {
            return Err(
              SqlError::new(
                InvalidIr,
                "`Aggregate` cid \{acid} does not correspond 1-to-1 with preceding aggregate `Compute`s",
                span,
              ),
            )
          }
          seen_agg_cids.set(acid, true)
        }
        let mut need_pre_cte = cur.has_take ||
          cur.has_aggregate ||
          !cur.window_computes.is_empty()
        if !need_pre_cte {
          for pcid in partition_cids {
            if cur.stage_computes.contains(pcid) {
              need_pre_cte = true
              break
            }
          }
        }
        if !need_pre_cte {
          for comp in pending_agg_computes {
            if self.expr_uses_stage_compute(comp.expr, cur) {
              need_pre_cte = true
              break
            }
          }
        }
        if need_pre_cte {
          let split_idx = if pending_agg_start_idx >= 0 {
            pending_agg_start_idx
          } else {
            i
          }
          cur = match
            self.split_stage_into_cte(
              cur, transforms, split_idx, false, false, span,
            ) {
            Ok(next) => next
            Err(e) => return Err(e)
          }
        }
        cur.has_aggregate = true
        cur.group_by = partition_cids.copy()
        cur.order_by = []
        for comp in pending_agg_computes {
          cur.agg_computes.set(comp.id, comp)
        }
        pending_agg_computes.clear()
        pending_agg_start_idx = -1
      }
      Filter(pred) => {
        match ensure_no_pending_agg(pred.span) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
        let open_after = self.stage_has_live_wildcard_before(
          transforms,
          i,
          cur.order_by,
        )
        if !cur.has_aggregate {
          if cur.has_take || !cur.window_computes.is_empty() {
            cur = match
              self.split_stage_into_cte(
                cur, transforms, i, open_after, true, span,
              ) {
              Ok(next) => next
              Err(e) => return Err(e)
            }
          } else if !open_after && self.expr_uses_stage_compute(pred, cur) {
            cur = match
              self.split_stage_into_cte(cur, transforms, i, false, true, span) {
              Ok(next) => next
              Err(e) => return Err(e)
            }
          }
          cur.wheres.push(pred)
        } else if cur.has_take ||
          cur.group_by.is_empty() ||
          self.expr_uses_post_agg_compute(pred, cur) {
          // B4: post-`take` filter, ANY filter after a 0-key global aggregate, or
          // a filter referencing post-aggregate `derive` must split a CTE and use outer `WHERE`.
          cur = match
            self.split_stage_into_cte(
              cur, transforms, i, open_after, true, span,
            ) {
            Ok(next) => next
            Err(e) => return Err(e)
          }
          cur.wheres.push(pred)
        } else {
          // Keyed `GROUP BY` aggregate with filter referencing only group keys & `agg_computes` -> `HAVING`.
          cur.havings.push(pred)
        }
      }
      Sort(sorts) => {
        match ensure_no_pending_agg(span) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
        let open_after = self.stage_has_live_wildcard_before(
          transforms,
          i,
          cur.order_by,
        )
        if cur.has_take {
          cur = match
            self.split_stage_into_cte(
              cur, transforms, i, open_after, true, span,
            ) {
            Ok(next) => next
            Err(e) => return Err(e)
          }
        }
        cur.order_by = sorts
      }
      Take(take) => {
        match ensure_no_pending_agg(span) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
        if !take.partition.is_empty() {
          if take.sort.is_empty() {
            return Err(
              SqlError::new(
                UnsupportedFeature,
                "partitioned `take` without an explicit `sort` is not supported in SQL backend",
                span,
                hint="add `sort ...` inside `group` before `take` (e.g. `group dept (sort -salary | take 2)`)",
              ),
            )
          }
          let part_range = match eval_partition_take_range(take, span) {
            Ok(r) => r
            Err(e) => return Err(e)
          }
          let open_after = self.stage_has_live_wildcard_before(
            transforms,
            i + 1,
            cur.order_by,
          )
          if open_after {
            return Err(
              SqlError::new(
                UnsupportedFeature,
                "partitioned `take` is not supported while wildcard `*` remains open",
                span,
                hint="close the schema with an explicit `select { ... }`",
              ),
            )
          }
          if cur.has_take ||
            cur.has_aggregate ||
            !cur.window_computes.is_empty() {
            cur = match
              self.split_stage_into_cte(cur, transforms, i, false, true, span) {
              Ok(next) => next
              Err(e) => return Err(e)
            }
          }
          let over_cids : Array[Int32] = []
          for pcid in take.partition {
            over_cids.push(pcid)
          }
          for cs in take.sort {
            over_cids.push(cs.column)
          }
          let over_ctx = self.build_stage_expr_ctx(
            cur,
            over_cids,
            None,
            false,
            !cur.joins.is_empty(),
            false,
            false,
          )
          let saved_bytes = self.budget.estimated_bytes
          let over_sql = match
            render_over_clause(take.partition, take.sort, None, span, over_ctx) {
            Ok(s) => s
            Err(e) => return Err(e)
          }
          match self.budget.charge_bytes(12, span) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
          match part_range {
            NoOp => {
              self.budget.estimated_bytes = saved_bytes
              continue
            }
            _ => ()
          }
          let rn_sql = "ROW_NUMBER() " + over_sql
          let carried_sort = cur.order_by.copy()
          let after_live_cids = self.collect_live_cids(
            transforms,
            i + 1,
            carried_sort,
          )
          let rank_cid = self.alloc_synth_cid()
          let cte_name = match self.alloc_cte_name(span) {
            Ok(n) => n
            Err(e) => return Err(e)
          }
          let q_cte = match quote_ident(cte_name, span) {
            Ok(q) => q
            Err(e) => return Err(e)
          }
          let (cte_select, pos_cols, rank_phys_opt) = match
            self.render_stage_select(
              cur,
              after_live_cids,
              cur.has_take,
              true,
              false,
              false,
              Some((rn_sql, rank_cid)),
              span,
            ) {
            Ok(triple) => triple
            Err(e) => return Err(e)
          }
          let rank_phys = match rank_phys_opt {
            Some(p) => p
            None =>
              return Err(
                SqlError::new(
                  InvalidIr,
                  "missing physical CTE column name for partitioned `take` rank",
                  span,
                ),
              )
          }
          self.ctes.push({ name: cte_name, body: Select(cte_select), })
          let next_source_cols : Map[Int32, SourceColInfo] = Map([])
          for idx in 0..<after_live_cids.length() {
            let cid = after_live_cids[idx]
            match pos_cols[idx] {
              Some(pcol) =>
                next_source_cols.set(cid, {
                  phys_name: pcol.phys_name,
                  table_qualifier: q_cte,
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
          next_source_cols.set(rank_cid, {
            phys_name: rank_phys,
            table_qualifier: q_cte,
            skip_when_wildcard_selected: false,
            owner_tref_id: None,
          })
          let next_stage = StageState::new_from_cte(
            cte_name,
            q_cte,
            next_source_cols,
            Map([]),
            Map([]),
            Map([]),
            Map([]),
            Map([]),
            carried_sort,
          )
          next_stage.wheres.push(
            build_partition_take_pred(rank_cid, part_range, span),
          )
          cur = next_stage
          continue
        }
        let clause = match eval_take_clause(take, span) {
          Ok(c) => c
          Err(e) => return Err(e)
        }
        let open_after = self.stage_has_live_wildcard_before(
          transforms,
          i,
          cur.order_by,
        )
        if cur.has_take {
          cur = match
            self.split_stage_into_cte(
              cur, transforms, i, open_after, true, span,
            ) {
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
      Join(side, right_tref, cond, jspan) => {
        match ensure_no_pending_agg(jspan) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
        cur = match
          self.apply_join_transform(
            cur, side, right_tref, cond, transforms, i, jspan,
          ) {
          Ok(next) => next
          Err(e) => return Err(e)
        }
      }
      Select(mid_cids) => {
        match ensure_no_pending_agg(span) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
        // Intermediate non-final `Select` splits a CTE boundary.
        cur = match
          self.split_intermediate_select(cur, mid_cids, transforms, i, span) {
          Ok(next) => next
          Err(e) => return Err(e)
        }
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
  match ensure_no_pending_agg(span) {
    Ok(_) => ()
    Err(e) => return Err(e)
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
  // B4.2: 0-key global aggregate whose final SELECT items contain no aggregate call and no SString
  // must wrap in a CTE appending `COUNT(*) AS _expr_k` so empty and non-empty inputs always yield 1 row.
  if self.stage_needs_global_agg_wrapper(cur, final_cids, span) {
    let cte_name = match self.alloc_cte_name(span) {
      Ok(n) => n
      Err(e) => return Err(e)
    }
    let q_cte = match quote_ident(cte_name, span) {
      Ok(q) => q
      Err(e) => return Err(e)
    }
    let inner_cids : Array[Int32] = []
    let seen_inner : Map[Int32, Bool] = Map([])
    for cid in final_cids {
      if !seen_inner.contains(cid) {
        seen_inner.set(cid, true)
        inner_cids.push(cid)
      }
    }
    if emit_order_by {
      for cs in cur.order_by {
        if !seen_inner.contains(cs.column) {
          seen_inner.set(cs.column, true)
          inner_cids.push(cs.column)
        }
      }
    }
    let (inner_sel, inner_pos_cols, _) = match
      self.render_stage_select(
        cur,
        inner_cids,
        cur.has_take,
        true,
        false,
        true,
        None,
        span,
      ) {
      Ok(triple) => triple
      Err(e) => return Err(e)
    }
    self.ctes.push({ name: cte_name, body: Select(inner_sel), })
    let outer_source_cols : Map[Int32, SourceColInfo] = Map([])
    for i in 0..<inner_cids.length() {
      let cid = inner_cids[i]
      match inner_pos_cols[i] {
        Some(pcol) =>
          outer_source_cols.set(cid, {
            phys_name: pcol.phys_name,
            table_qualifier: q_cte,
            skip_when_wildcard_selected: false,
            owner_tref_id: None,
          })
        None =>
          return Err(
            SqlError::new(
              InvalidIr,
              "missing physical CTE column name for global aggregate cid \{cid}",
              span,
            ),
          )
      }
    }
    let outer_order : Array[@rq.ColumnSort] = if emit_order_by {
      cur.order_by.copy()
    } else {
      []
    }
    let outer_stage = StageState::new_from_cte(
      cte_name,
      q_cte,
      outer_source_cols,
      Map([]),
      Map([]),
      Map([]),
      Map([]),
      Map([]),
      outer_order,
    )
    let (outer_sel, outer_pos_cols, _) = match
      self.render_stage_select(
        outer_stage,
        final_cids,
        emit_order_by,
        is_cte,
        force_alias_extra_singles,
        false,
        None,
        span,
      ) {
      Ok(triple) => triple
      Err(e) => return Err(e)
    }
    return Ok((Select(outer_sel), outer_pos_cols))
  }
  let (sel, pos_cols, _) = match
    self.render_stage_select(
      cur,
      final_cids,
      emit_order_by,
      is_cte,
      force_alias_extra_singles,
      false,
      None,
      span,
    ) {
    Ok(triple) => triple
    Err(e) => return Err(e)
  }
  Ok((Select(sel), pos_cols))
}

///|
/// Check whether any live `cid` crossing boundary `from_idx` from the current stage
/// (excluding right-hand `Join` wildcards introduced at `>= from_idx`) is a `TableWildcard`.
fn Planner::stage_has_live_wildcard_before(
  self : Planner,
  transforms : Array[@rq.Transform],
  from_idx : Int32,
  carried_sort : Array[@rq.ColumnSort],
) -> Bool {
  let live = self.collect_live_cids(transforms, from_idx, carried_sort)
  for cid in live {
    if self.is_wildcard_cid(cid) {
      return true
    }
  }
  false
}

///|
/// Initialize Stage 0 from `From(tref)`, materializing any non-`ExternRef` `TableDecl`
/// as a topological CTE and populating `source_cols`, `active_tref_quals`, and `wildcard_cids`.
fn Planner::init_stage_from_tref(
  self : Planner,
  tref : @rq.TableRef,
  decl : @rq.TableDecl,
  consumer_is_closed : Bool,
  inlined_tref_map : Map[Int32, Int32],
  inlined_remapped_cids : Map[Int32, Bool],
  span : @syntax.Span,
) -> Result[StageState, SqlError] {
  let source_cols : Map[Int32, SourceColInfo] = Map([])
  let used_stage_aliases : Map[String, Bool] = Map([])
  let active_tref_quals : Map[Int32, String] = Map([])
  let wildcard_cids : Map[Int32, Int32] = Map([])
  match decl.relation.kind {
    Loop(_, _, _) =>
      Err(
        SqlError::new(
          UnsupportedTransform,
          "recursive `loop` table is not supported yet in SQL backend",
          decl.relation.span,
        ),
      )
    ExternRef(parts) => {
      let q_path = match quote_table_path(parts, decl.relation.span) {
        Ok(q) => q
        Err(e) => return Err(e)
      }
      let last_seg = parts[parts.length() - 1]
      let preferred_raw = match tref.name {
        Some(n) if !n.is_empty() => n
        _ => last_seg
      }
      let (raw_alias, q_alias) = match
        alloc_stage_alias(used_stage_aliases, preferred_raw, decl.relation.span) {
        Ok(pair) => pair
        Err(e) => return Err(e)
      }
      let from_sql = if parts.length() == 1 && raw_alias == last_seg {
        q_path
      } else {
        q_path + " AS " + q_alias
      }
      active_tref_quals.set(tref.id, q_alias)
      for pair in tref.columns {
        match pair {
          (Wildcard, wc_cid) => wildcard_cids.set(wc_cid, tref.id)
          (Single(Some(col_name)), cid) =>
            source_cols.set(cid, {
              phys_name: col_name,
              table_qualifier: q_alias,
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
        joins: [],
        used_stage_aliases,
        active_tref_quals,
        inlined_tref_map,
        inlined_remapped_cids,
        source_cols,
        wildcard_cids,
        stage_computes: Map([]),
        window_computes: Map([]),
        wheres: [],
        has_aggregate: false,
        group_by: [],
        agg_computes: Map([]),
        post_agg_computes: Map([]),
        havings: [],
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
      let (_, q_cte) = match
        alloc_stage_alias(used_stage_aliases, mat.cte_name, span) {
        Ok(pair) => pair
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
        active_tref_quals.set(tref.id, q_cte)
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
                table_qualifier: q_cte,
                skip_when_wildcard_selected: pcol.projected_with_wildcard_same_name,
                owner_tref_id: Some(tref.id),
              })
            (Single(Some(cname)), None) =>
              source_cols.set(cid, {
                phys_name: cname,
                table_qualifier: q_cte,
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
                table_qualifier: q_cte,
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
        joins: [],
        used_stage_aliases,
        active_tref_quals,
        inlined_tref_map,
        inlined_remapped_cids,
        source_cols,
        wildcard_cids,
        stage_computes: Map([]),
        window_computes: Map([]),
        wheres: [],
        has_aggregate: false,
        group_by: [],
        agg_computes: Map([]),
        post_agg_computes: Map([]),
        havings: [],
        order_by: [],
        take: None,
        has_take: false,
      })
    }
  }
}

///|
/// Apply `Transform::Join(side, right_tref, cond, jspan)` enforcing all B3a–B3d boundaries:
/// - B3a: split left CTE on `has_take`, `has_aggregate`, `Right`/`Full` with `wheres`, or
///   `stage_computes` (rejecting open-wildcard `stage_computes` + `Right`/`Full`);
/// - B3b: multi-wildcard CTE splits rejected inside CTE boundaries;
/// - B3c: right-side `TableDecl` trailing-sort rejection + `Wildcard + Single` aliasing/rejection;
/// - B3d: case-insensitive stage alias dedup on raw names + multi-segment `AS alias`.
fn Planner::apply_join_transform(
  self : Planner,
  stage : StageState,
  side : @rq.JoinSide,
  right_tref : @rq.TableRef,
  cond : @rq.Expr,
  transforms : Array[@rq.Transform],
  join_idx : Int32,
  jspan : @syntax.Span,
) -> Result[StageState, SqlError] {
  let mut cur = stage
  let left_open = self.stage_has_live_wildcard_before(
    transforms,
    join_idx,
    cur.order_by,
  )
  let is_right_or_full = side == Right || side == Full
  // B3a: left-side pre-split check
  if left_open && is_right_or_full && !cur.stage_computes.is_empty() {
    let mut has_deferred_scalar = cur.window_computes.is_empty()
    if !has_deferred_scalar {
      let join_live = self.collect_live_cids(transforms, join_idx, cur.order_by)
      for cid in join_live {
        if cur.stage_computes.contains(cid) && !depends_on_window(cur, cid) {
          has_deferred_scalar = true
          break
        }
      }
    }
    if has_deferred_scalar {
      return Err(
        SqlError::new(
          UnsupportedFeature,
          "cannot apply `\{side.as_str()}` join after `derive` while left-hand wildcard `*` remains open",
          jspan,
          hint="close the left schema with an explicit `select { ... }` before `join side:\{side.as_str()}`",
        ),
      )
    }
  }
  let need_left_split = cur.has_take ||
    cur.has_aggregate ||
    !cur.window_computes.is_empty() ||
    (is_right_or_full && !cur.wheres.is_empty()) ||
    (!left_open && !cur.stage_computes.is_empty())
  if need_left_split {
    cur = match
      self.split_stage_into_cte(
        cur, transforms, join_idx, left_open, true, jspan,
      ) {
      Ok(next) => next
      Err(e) => return Err(e)
    }
  }
  // Right-side `TableDecl` resolution & materialization (B3b, B3c, B3d)
  let right_decl = match self.require_table_decl(right_tref.source, jspan) {
    Ok(d) => d
    Err(e) => return Err(e)
  }
  let (right_table_sql, right_qual) : (String, String) = match
    right_decl.relation.kind {
    Loop(_, _, _) =>
      return Err(
        SqlError::new(
          UnsupportedTransform,
          "recursive `loop` table is not supported yet in SQL backend",
          right_decl.relation.span,
        ),
      )
    ExternRef(parts) => {
      let q_path = match quote_table_path(parts, right_decl.relation.span) {
        Ok(q) => q
        Err(e) => return Err(e)
      }
      let last_seg = parts[parts.length() - 1]
      let preferred_raw = match right_tref.name {
        Some(n) if !n.is_empty() => n
        _ => last_seg
      }
      let (raw_alias, q_alias) = match
        alloc_stage_alias(
          cur.used_stage_aliases,
          preferred_raw,
          right_decl.relation.span,
        ) {
        Ok(pair) => pair
        Err(e) => return Err(e)
      }
      let table_sql = if parts.length() == 1 && raw_alias == last_seg {
        q_path
      } else {
        q_path + " AS " + q_alias
      }
      cur.active_tref_quals.set(right_tref.id, q_alias)
      for pair in right_tref.columns {
        match pair {
          (Wildcard, wc_cid) => cur.wildcard_cids.set(wc_cid, right_tref.id)
          (Single(Some(col_name)), cid) =>
            cur.source_cols.set(cid, {
              phys_name: col_name,
              table_qualifier: q_alias,
              skip_when_wildcard_selected: false,
              owner_tref_id: Some(right_tref.id),
            })
          (Single(None), _) =>
            return Err(
              SqlError::new(
                InvalidIdentifier,
                "external joined table column cannot have an empty/anonymous name",
                jspan,
              ),
            )
        }
      }
      (table_sql, q_alias)
    }
    Literal(_, _) | SString(_) | Pipeline(_) => {
      if self.table_decl_has_trailing_untaken_sort(right_decl) {
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "right-hand table of `join` has an unconsumed trailing `sort` without `take`",
            jspan,
            hint="pair `sort` with `take` inside the joined table or apply `sort` after `join`",
          ),
        )
      }
      let right_wc_selected = self.downstream_selects_tref_wildcard(
        transforms,
        join_idx + 1,
        right_tref,
      )
      let right_has_wc_and_singles = table_decl_has_wildcard_and_singles(
        right_decl,
      )
      if right_wc_selected &&
        right_has_wc_and_singles &&
        self.open_consumer_must_inline_table_decl(
          right_decl, right_tref, transforms,
        ) {
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "right-hand table of `join` exposes wildcard plus anonymous, shadowing, or externally referenced derived columns while selected openly with `*`",
            jspan,
            hint="close the schema with an explicit `select { ... }` on the joined table or outer query",
          ),
        )
      }
      let force_alias_extra = !right_wc_selected && right_has_wc_and_singles
      let mat = match
        self.materialize_table_decl(right_decl, force_alias_extra, jspan) {
        Ok(m) => m
        Err(e) => return Err(e)
      }
      let q_cte = match quote_ident(mat.cte_name, jspan) {
        Ok(q) => q
        Err(e) => return Err(e)
      }
      let preferred_raw = match right_tref.name {
        Some(n) if !n.is_empty() => n
        _ => mat.cte_name
      }
      let (raw_alias, q_alias) = match
        alloc_stage_alias(cur.used_stage_aliases, preferred_raw, jspan) {
        Ok(pair) => pair
        Err(e) => return Err(e)
      }
      let table_sql = if raw_alias == mat.cte_name {
        q_cte
      } else {
        q_cte + " AS " + q_alias
      }
      let mut has_wildcard = false
      for rel_col in right_decl.relation.columns {
        match rel_col {
          Wildcard => has_wildcard = true
          Single(_) => ()
        }
      }
      if has_wildcard {
        cur.active_tref_quals.set(right_tref.id, q_alias)
      }
      let pos_count = mat.pos_cols.length()
      for i in 0..<right_tref.columns.length() {
        let (rel_col, cid) = right_tref.columns[i]
        if i < pos_count {
          match (rel_col, mat.pos_cols[i]) {
            (Wildcard, _) => cur.wildcard_cids.set(cid, right_tref.id)
            (Single(_), Some(pcol)) =>
              cur.source_cols.set(cid, {
                phys_name: pcol.phys_name,
                table_qualifier: q_alias,
                skip_when_wildcard_selected: pcol.projected_with_wildcard_same_name,
                owner_tref_id: Some(right_tref.id),
              })
            (Single(Some(cname)), None) =>
              cur.source_cols.set(cid, {
                phys_name: cname,
                table_qualifier: q_alias,
                skip_when_wildcard_selected: false,
                owner_tref_id: Some(right_tref.id),
              })
            (Single(None), None) =>
              return Err(
                SqlError::new(
                  InvalidIr,
                  "anonymous joined CTE column at position \{i} has no mapped physical column name",
                  jspan,
                ),
              )
          }
        } else {
          match rel_col {
            Wildcard => cur.wildcard_cids.set(cid, right_tref.id)
            Single(Some(cname)) =>
              cur.source_cols.set(cid, {
                phys_name: cname,
                table_qualifier: q_alias,
                skip_when_wildcard_selected: false,
                owner_tref_id: Some(right_tref.id),
              })
            Single(None) =>
              return Err(
                SqlError::new(
                  InvalidIdentifier,
                  "wildcard-materialized joined column cannot have an empty name",
                  jspan,
                ),
              )
          }
        }
      }
      (table_sql, q_alias)
    }
  }
  let _ = right_qual
  // Render `ON` condition with full table qualification and aggregates disallowed (B6).
  let cond_cids : Array[Int32] = []
  let cond_seen : Map[Int32, Bool] = Map([])
  collect_expr_cids(cond, cond_cids, cond_seen)
  let on_ctx = self.build_stage_expr_ctx(
    cur,
    cond_cids,
    None,
    false,
    true,
    false,
    false,
  )
  let on_r = match render_expr(cond, on_ctx) {
    Ok(r) => r
    Err(e) => return Err(e)
  }
  cur.joins.push({ side, table_sql: right_table_sql, on_sql: on_r.sql, })
  Ok(cur)
}

///|
/// Recursively check (with cycle protection) whether `cid` belongs to `stage.window_computes`
/// or transitively references `stage.window_computes` through `stage.stage_computes`.
fn cid_depends_on_window_inner(
  stage : StageState,
  cid : Int32,
  visited : Map[Int32, Bool],
) -> Bool {
  if stage.window_computes.contains(cid) {
    return true
  }
  if visited.contains(cid) {
    return false
  }
  match stage.stage_computes.get(cid) {
    Some(comp) => {
      visited.set(cid, true)
      expr_depends_on_window_inner(stage, comp.expr, visited)
    }
    None => false
  }
}

///|
fn expr_depends_on_window_inner(
  stage : StageState,
  expr : @rq.Expr,
  visited : Map[Int32, Bool],
) -> Bool {
  if stage.window_computes.is_empty() {
    return false
  }
  let refs : Array[Int32] = []
  let seen : Map[Int32, Bool] = Map([])
  collect_expr_cids(expr, refs, seen)
  for rcid in refs {
    if cid_depends_on_window_inner(stage, rcid, visited) {
      return true
    }
  }
  false
}

///|
fn depends_on_window(stage : StageState, cid : Int32) -> Bool {
  if stage.window_computes.is_empty() {
    return false
  }
  cid_depends_on_window_inner(stage, cid, Map([]))
}

///|
fn expr_depends_on_window(stage : StageState, expr : @rq.Expr) -> Bool {
  if stage.window_computes.is_empty() {
    return false
  }
  expr_depends_on_window_inner(stage, expr, Map([]))
}

///|
/// Check whether a new window `Compute` (its function expression, `partition`, `sort`, or `frame`)
/// directly or indirectly references any existing window in `stage.window_computes`.
fn window_compute_depends_on_window(
  stage : StageState,
  comp : @rq.Compute,
  win : @rq.Window,
) -> Bool {
  if stage.window_computes.is_empty() {
    return false
  }
  if expr_depends_on_window(stage, comp.expr) {
    return true
  }
  for pcid in win.partition {
    if depends_on_window(stage, pcid) {
      return true
    }
  }
  for cs in win.sort {
    if depends_on_window(stage, cs.column) {
      return true
    }
  }
  match win.frame {
    Some(wf) => {
      match wf.start {
        Some(se) => if expr_depends_on_window(stage, se) { return true }
        None => ()
      }
      match wf.end {
        Some(ee) => if expr_depends_on_window(stage, ee) { return true }
        None => ()
      }
    }
    None => ()
  }
  false
}

///|
/// Check whether `expr` references any **named** window compute (`name is Some(_)`)
/// in `stage.window_computes` (Rec 2: splits CTE under closed schema to avoid re-evaluating windows).
fn Planner::expr_uses_named_window_compute(
  self : Planner,
  expr : @rq.Expr,
  stage : StageState,
) -> Bool {
  let _ = self
  if stage.window_computes.is_empty() {
    return false
  }
  let refs : Array[Int32] = []
  let seen : Map[Int32, Bool] = Map([])
  collect_expr_cids(expr, refs, seen)
  for cid in refs {
    match stage.window_computes.get(cid) {
      Some(w) if w.name is Some(_) => return true
      _ => ()
    }
  }
  false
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
/// Check whether `expr` references any `cid` computed in `stage.post_agg_computes`.
fn Planner::expr_uses_post_agg_compute(
  self : Planner,
  expr : @rq.Expr,
  stage : StageState,
) -> Bool {
  let _ = self
  if stage.post_agg_computes.is_empty() {
    return false
  }
  let refs : Array[Int32] = []
  let seen : Map[Int32, Bool] = Map([])
  collect_expr_cids(expr, refs, seen)
  for cid in refs {
    if stage.post_agg_computes.contains(cid) {
      return true
    }
  }
  false
}

///|
/// Return `true` when `stage` is a 0-key global aggregate whose projected `select_cids`
/// contain neither any SQL aggregate function call nor any raw `SString` (B4.2).
fn Planner::stage_needs_global_agg_wrapper(
  self : Planner,
  stage : StageState,
  select_cids : Array[Int32],
  span : @syntax.Span,
) -> Bool {
  if !stage.has_aggregate ||
    !stage.group_by.is_empty() ||
    select_cids.is_empty() {
    return false
  }
  let ctx = self.build_stage_expr_ctx(
    stage,
    select_cids,
    None,
    false,
    !stage.joins.is_empty(),
    true,
    false,
  )
  for cid in select_cids {
    if expr_contains_aggregate_or_sstring(
        { kind: ColumnRef(cid), span, },
        ctx.bindings,
        [],
      ) {
      return false
    }
  }
  true
}

///|
/// Resolve a `cid` into a `SourceColInfo` if it comes from `stage`'s `FROM`/`JOIN` sources
/// (including wildcard-origin columns belonging to `stage.active_tref_quals` via `inlined_tref_map`).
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
            TableColumn(_, tref_id, col_name) if !col_name.is_empty() => {
              let resolved_tid = resolve_inlined_tref_id(
                tref_id,
                stage.inlined_tref_map,
              )
              match stage.active_tref_quals.get(resolved_tid) {
                Some(qual) =>
                  Some({
                    phys_name: col_name,
                    table_qualifier: qual,
                    skip_when_wildcard_selected: false,
                    owner_tref_id: Some(resolved_tid),
                  })
                None => None
              }
            }
            _ => None
          }
        None => None
      }
  }
}

///|
/// Build an `ExprRenderCtx` for `stage` binding source columns to `Source(phys_name, table_qual)`,
/// scalar/aggregate computes to `Inline(comp.expr)`, and atomic window computes to `InlineWindow(comp)`.
fn Planner::build_stage_expr_ctx(
  self : Planner,
  stage : StageState,
  extra_cids : Array[Int32],
  order_by_aliases : Map[String, Array[Int32]]?,
  order_by_has_wildcard : Bool,
  qualify_source_cols : Bool,
  allow_aggregates : Bool,
  allow_windows : Bool,
) -> ExprRenderCtx {
  let bindings : Map[Int32, ColBinding] = Map([])
  for cid, info in stage.source_cols {
    bindings.set(cid, Source(info.phys_name, info.table_qualifier))
  }
  for cid, comp in stage.stage_computes {
    bindings.set(cid, Inline(comp.expr))
  }
  for cid, comp in stage.window_computes {
    bindings.set(cid, InlineWindow(comp))
  }
  if allow_aggregates {
    for cid, comp in stage.agg_computes {
      bindings.set(cid, Inline(comp.expr))
    }
    for cid, comp in stage.post_agg_computes {
      bindings.set(cid, Inline(comp.expr))
    }
  }
  // Ensure any wildcard-origin TableColumn referenced in `extra_cids` is bound too.
  for cid in extra_cids {
    if !bindings.contains(cid) {
      match self.lookup_stage_source_col(stage, cid) {
        Some(info) =>
          bindings.set(cid, Source(info.phys_name, info.table_qualifier))
        None => ()
      }
    }
  }
  // Also scan `query.columns` for any TableColumn belonging to `active_tref_quals`
  // (resolved through `inlined_tref_map`) so deeply nested inlined expressions find their source columns.
  if !stage.active_tref_quals.is_empty() {
    for meta in self.query.columns {
      if !bindings.contains(meta.id) {
        match meta.origin {
          TableColumn(_, tref_id, col_name) if !col_name.is_empty() => {
            let resolved_tid = resolve_inlined_tref_id(
              tref_id,
              stage.inlined_tref_map,
            )
            match stage.active_tref_quals.get(resolved_tid) {
              Some(qual) => bindings.set(meta.id, Source(col_name, qual))
              None => ()
            }
          }
          _ => ()
        }
      }
    }
  }
  {
    query: self.query,
    dialect: self.dialect,
    bindings,
    qualify_source_cols,
    allow_aggregates,
    allow_windows,
    order_by_aliases,
    order_by_has_wildcard,
    expanding_cids: [],
    budget: self.budget,
  }
}

///|
/// Resolve the underlying active `TableRef.id` owning a wildcard `cid` in `stage`.
fn Planner::resolve_wildcard_tref_id(
  self : Planner,
  stage : StageState,
  wc_cid : Int32,
) -> Int32? {
  let raw_tid : Int32? = match stage.wildcard_cids.get(wc_cid) {
    Some(tid) => Some(tid)
    None =>
      match self.query.column_meta(wc_cid) {
        Some(meta) =>
          match meta.origin {
            TableWildcard(_, tref_id) => Some(tref_id)
            _ => None
          }
        None => None
      }
  }
  match raw_tid {
    Some(tid) => Some(resolve_inlined_tref_id(tid, stage.inlined_tref_map))
    None => None
  }
}

///|
/// Verify that an open-wildcard CTE split on a multi-table (`!stage.joins.is_empty()`) stage
/// has no live column (directly or transitively through chained `stage.stage_computes`)
/// originating from any joined table other than `wc_tref_id` (and no other `TableWildcard`).
/// Uses a worklist with cycle protection (`visited`) so arbitrary compute chains are checked cleanly.
fn Planner::check_open_multi_table_split_safe(
  self : Planner,
  stage : StageState,
  root_cids : Array[Int32],
  wc_cid : Int32,
  wc_tref_id : Int32,
  skip_cids : Map[Int32, Bool],
  span : @syntax.Span,
) -> Result[Unit, SqlError] {
  if stage.joins.is_empty() {
    return Ok(())
  }
  let worklist : Array[Int32] = []
  let visited : Map[Int32, Bool] = Map([])
  for cid in root_cids {
    if !visited.contains(cid) {
      visited.set(cid, true)
      worklist.push(cid)
    }
  }
  let mut idx : Int32 = 0
  while idx < worklist.length() {
    let cid = worklist[idx]
    idx += 1
    if cid == wc_cid || skip_cids.contains(cid) {
      continue
    }
    if self.is_wildcard_cid(cid) {
      return Err(
        SqlError::new(
          UnsupportedFeature,
          "cannot split an open-wildcard CTE across a multi-table `join` while another table wildcard remains live",
          span,
          hint="close the schema with an explicit `select { ... }` without wildcards",
        ),
      )
    }
    match stage.window_computes.get(cid) {
      Some(comp) => {
        let refs : Array[Int32] = []
        let rseen : Map[Int32, Bool] = Map([])
        collect_expr_cids(comp.expr, refs, rseen)
        for rcid in refs {
          if !visited.contains(rcid) {
            visited.set(rcid, true)
            worklist.push(rcid)
          }
        }
        match comp.window {
          Some(win) => {
            for pcid in win.partition {
              if !visited.contains(pcid) {
                visited.set(pcid, true)
                worklist.push(pcid)
              }
            }
            for cs in win.sort {
              if !visited.contains(cs.column) {
                visited.set(cs.column, true)
                worklist.push(cs.column)
              }
            }
            match win.frame {
              Some(wf) => {
                match wf.start {
                  Some(se) => {
                    let srefs : Array[Int32] = []
                    let sseen : Map[Int32, Bool] = Map([])
                    collect_expr_cids(se, srefs, sseen)
                    for rcid in srefs {
                      if !visited.contains(rcid) {
                        visited.set(rcid, true)
                        worklist.push(rcid)
                      }
                    }
                  }
                  None => ()
                }
                match wf.end {
                  Some(ee) => {
                    let erefs : Array[Int32] = []
                    let eseen : Map[Int32, Bool] = Map([])
                    collect_expr_cids(ee, erefs, eseen)
                    for rcid in erefs {
                      if !visited.contains(rcid) {
                        visited.set(rcid, true)
                        worklist.push(rcid)
                      }
                    }
                  }
                  None => ()
                }
              }
              None => ()
            }
          }
          None => ()
        }
        continue
      }
      None => ()
    }
    match stage.stage_computes.get(cid) {
      Some(comp) => {
        let refs : Array[Int32] = []
        let rseen : Map[Int32, Bool] = Map([])
        collect_expr_cids(comp.expr, refs, rseen)
        for rcid in refs {
          if !visited.contains(rcid) {
            visited.set(rcid, true)
            worklist.push(rcid)
          }
        }
        continue
      }
      None => ()
    }
    match self.lookup_stage_source_col(stage, cid) {
      Some(info) =>
        match info.owner_tref_id {
          Some(tid) if resolve_inlined_tref_id(tid, stage.inlined_tref_map) ==
            wc_tref_id => ()
          _ =>
            return Err(
              SqlError::new(
                UnsupportedFeature,
                "cannot split an open-wildcard CTE across a multi-table `join` while columns from other joined tables remain live",
                span,
                hint="close the schema with an explicit `select { ... }` without wildcards",
              ),
            )
        }
      None =>
        match self.query.column_meta(cid) {
          Some(meta) =>
            match meta.origin {
              TableColumn(_, tref_id, _) =>
                if resolve_inlined_tref_id(tref_id, stage.inlined_tref_map) !=
                  wc_tref_id {
                  return Err(
                    SqlError::new(
                      UnsupportedFeature,
                      "cannot split an open-wildcard CTE across a multi-table `join` while columns from other joined tables remain live",
                      meta.span,
                      hint="close the schema with an explicit `select { ... }` without wildcards",
                    ),
                  )
                }
              _ =>
                return Err(
                  SqlError::new(
                    UnsupportedFeature,
                    "cannot split an open-wildcard CTE across a multi-table `join` while columns outside the projected wildcard remain live",
                    meta.span,
                    hint="close the schema with an explicit `select { ... }` without wildcards",
                  ),
                )
            }
          None =>
            return Err(
              SqlError::new(
                InvalidIr,
                "column id \{cid} does not exist in Query.columns",
                span,
              ),
            )
        }
    }
  }
  Ok(())
}

///|
/// Finalize the current `StageState` as a CTE `table_k` before transform `split_idx`,
/// and return the fresh outer `StageState` reading `FROM table_k`.
/// - When `open_downstream` is `false` (CLOSED): projects ONLY `live_cids` (no `*`, zero shadowing!).
/// - When `open_downstream` is `true` (OPEN `*`): projects ONLY the single live wildcard
///   inside the CTE (`WHERE`/`ORDER BY` inline computes) and defers `stage_computes` to the outer stage!
///   Rejects `>= 2` live wildcards across the CTE boundary (B3b) and multi-table open splits needing
///   non-wildcard columns from other joined tables.
/// - `carry_sort`: set `false` when splitting before `Aggregate` so pre-aggregate `sort` never leaks out.
fn Planner::split_stage_into_cte(
  self : Planner,
  stage : StageState,
  transforms : Array[@rq.Transform],
  split_idx : Int32,
  open_downstream : Bool,
  carry_sort : Bool,
  span : @syntax.Span,
) -> Result[StageState, SqlError] {
  let carried_sort : Array[@rq.ColumnSort] = if carry_sort {
    stage.order_by.copy()
  } else {
    []
  }
  let live_cids = self.collect_live_cids(transforms, split_idx, carried_sort)
  if open_downstream {
    // Open `*` split: find all live wildcard cids crossing this CTE boundary.
    let live_wc_cids : Array[Int32] = []
    for cid in live_cids {
      if self.is_wildcard_cid(cid) {
        live_wc_cids.push(cid)
      }
    }
    if live_wc_cids.is_empty() {
      for wc_cid, _ in stage.wildcard_cids {
        live_wc_cids.push(wc_cid)
      }
    }
    if live_wc_cids.length() >= 2 {
      return Err(
        SqlError::new(
          UnsupportedFeature,
          "cannot split a CTE projecting multiple table wildcards (`t1.*, t2.*`)",
          span,
          hint="close the schema with an explicit `select { ... }`",
        ),
      )
    }
    if live_wc_cids.is_empty() {
      return Err(
        SqlError::new(
          InvalidIr,
          "expected wildcard column in open-schema CTE split",
          span,
        ),
      )
    }
    let wc_cid = live_wc_cids[0]
    let wc_tref_id = match self.resolve_wildcard_tref_id(stage, wc_cid) {
      Some(tid) => tid
      None =>
        return Err(
          SqlError::new(
            InvalidIr,
            "wildcard cid \{wc_cid} has no owning table reference",
            span,
          ),
        )
    }
    // B3: Collect live window computations (and window-dependent stage computes) that MUST be
    // materialized inside this CTE (never deferred past WHERE/LIMIT/JOIN/nested window!).
    let mut must_materialize : Array[Int32] = []
    let must_mat_set : Map[Int32, Bool] = Map([])
    if !stage.window_computes.is_empty() {
      for cid in live_cids {
        if !self.is_wildcard_cid(cid) && depends_on_window(stage, cid) {
          must_materialize.push(cid)
          must_mat_set.set(cid, true)
        }
      }
    }
    if !must_materialize.is_empty() {
      // 1. Extract final `Select(fcids)` and build position & occurrence-count maps.
      let fcids = match transforms[transforms.length() - 1] {
        Select(cids) => cids
        _ =>
          return Err(
            SqlError::new(
              UnsupportedFeature,
              "cannot split an open-wildcard CTE without a trailing `Select`",
              span,
              hint="close the schema with an explicit `select { ... }`",
            ),
          )
      }
      let fcid_pos : Map[Int32, Int32] = Map([])
      let fcid_count : Map[Int32, Int32] = Map([])
      for idx in 0..<fcids.length() {
        let fcid = fcids[idx]
        if !fcid_pos.contains(fcid) {
          fcid_pos.set(fcid, idx)
        }
        let prev = fcid_count.get(fcid).unwrap_or(0)
        fcid_count.set(fcid, prev + 1)
      }
      // 2. Verify `wc_cid` appears exactly once in `fcids`.
      let wc_pos = match (fcid_pos.get(wc_cid), fcid_count.get(wc_cid)) {
        (Some(p), Some(1)) => p
        _ =>
          return Err(
            SqlError::new(
              UnsupportedFeature,
              "cannot split an open-wildcard CTE when wildcard `*` is missing or duplicated in the final `Select`",
              span,
              hint="close the schema with an explicit `select { ... }`",
            ),
          )
      }
      // 3. Verify every initial `mcid` appears exactly once in `fcids` strictly after `wc_pos`,
      //    and record the rightmost materialized index `max_mat_pos`.
      let mut max_mat_pos : Int32 = wc_pos
      for mcid in must_materialize {
        match (fcid_pos.get(mcid), fcid_count.get(mcid)) {
          (Some(p), Some(1)) if p > wc_pos =>
            if p > max_mat_pos {
              max_mat_pos = p
            }
          _ =>
            return Err(
              SqlError::new(
                UnsupportedFeature,
                "cannot split an open-wildcard CTE when window column is dropped, duplicated, shadowed, or placed before wildcard `*`",
                span,
                hint="close the schema with an explicit `select { ... }`",
              ),
            )
        }
      }
      let is_prior_baked = fn(cid : Int32) -> Bool {
        match stage.source_cols.get(cid) {
          Some(info) if info.skip_when_wildcard_selected =>
            match info.owner_tref_id {
              Some(tid) =>
                resolve_inlined_tref_id(tid, stage.inlined_tref_map) ==
                wc_tref_id
              None => false
            }
          _ => false
        }
      }
      // 4. Preserve exact output column order across `(wc_pos + 1)..<max_mat_pos`:
      //    - Leading columns already baked into `table_prev.*` may appear only before any newly materialized column.
      //    - Preceding `stage.stage_computes` between `wc_pos` and `max_mat_pos` are promoted into `must_mat_set`
      //      so `[*, a, r]` keeps its exact order (and shadowing/anonymous `a` is caught below).
      //    - Any other column between `wc_pos` and `max_mat_pos` (e.g. a downstream `JOIN` column) cannot preserve order.
      let mut seen_new_mat = false
      for idx in (wc_pos + 1)..<max_mat_pos {
        let fcid = fcids[idx]
        if must_mat_set.contains(fcid) {
          seen_new_mat = true
        } else if is_prior_baked(fcid) {
          if seen_new_mat {
            return Err(
              SqlError::new(
                UnsupportedFeature,
                "cannot split an open-wildcard CTE without reordering previously materialized columns relative to new window columns",
                span,
                hint="close the schema with an explicit `select { ... }`",
              ),
            )
          }
        } else if stage.stage_computes.contains(fcid) {
          if fcid_count.get(fcid) != Some(1) {
            return Err(
              SqlError::new(
                UnsupportedFeature,
                "cannot split an open-wildcard CTE when derived column between `*` and window column is duplicated in the final `Select`",
                span,
                hint="close the schema with an explicit `select { ... }`",
              ),
            )
          }
          must_mat_set.set(fcid, true)
          seen_new_mat = true
        } else {
          return Err(
            SqlError::new(
              UnsupportedFeature,
              "cannot split an open-wildcard CTE without reordering columns placed between wildcard `*` and window columns",
              span,
              hint="close the schema with an explicit `select { ... }`",
            ),
          )
        }
      }
      // Reject any prior-baked column placed after `max_mat_pos` (already inside `table_prev.*` before new columns).
      for idx in (max_mat_pos + 1)..<fcids.length() {
        if is_prior_baked(fcids[idx]) {
          return Err(
            SqlError::new(
              UnsupportedFeature,
              "cannot split an open-wildcard CTE without reordering previously materialized columns relative to new window columns",
              span,
              hint="close the schema with an explicit `select { ... }`",
            ),
          )
        }
      }
      // 5. Rebuild `must_materialize` in exact ascending `fcids` order.
      let ordered_must_materialize : Array[Int32] = []
      for idx in (wc_pos + 1)..<(max_mat_pos + 1) {
        let fcid = fcids[idx]
        if must_mat_set.contains(fcid) {
          ordered_must_materialize.push(fcid)
        }
      }
      must_materialize = ordered_must_materialize
      // 6. Validate B3 non-anonymous, non-shadowing, and case-insensitive uniqueness on every materialized column.
      let forbidden_lower : Map[String, Bool] = Map([])
      for col_meta in self.query.columns {
        if stage.inlined_remapped_cids.contains(col_meta.id) {
          continue
        }
        match col_meta.origin {
          TableColumn(_, tid, cname) if !cname.is_empty() &&
            resolve_inlined_tref_id(tid, stage.inlined_tref_map) == wc_tref_id =>
            forbidden_lower.set(ascii_to_lower(cname), true)
          _ => ()
        }
      }
      for _, info in stage.source_cols {
        if !info.phys_name.is_empty() {
          forbidden_lower.set(ascii_to_lower(info.phys_name), true)
        }
      }
      let batch_lower : Map[String, Bool] = Map([])
      for mcid in must_materialize {
        let name_opt : String? = match stage.window_computes.get(mcid) {
          Some(c) => c.name
          None =>
            match stage.stage_computes.get(mcid) {
              Some(c) => c.name
              None =>
                match self.query.column_meta(mcid) {
                  Some(m) => m.name
                  None => None
                }
            }
        }
        let col_name = match name_opt {
          Some(n) if !n.is_empty() => n
          _ =>
            return Err(
              SqlError::new(
                UnsupportedFeature,
                "cannot split an open-wildcard CTE with an anonymous window or derived expression",
                span,
                hint="name the column or close the schema with an explicit `select { ... }`",
              ),
            )
        }
        let key = ascii_to_lower(col_name)
        if batch_lower.contains(key) || forbidden_lower.contains(key) {
          return Err(
            SqlError::new(
              UnsupportedFeature,
              "cannot split an open-wildcard CTE when column `\{col_name}` conflicts with an existing column name",
              span,
              hint="choose a distinct column name or close the schema with an explicit `select { ... }`",
            ),
          )
        }
        batch_lower.set(key, true)
      }
    }
    // On multi-table stages, transitively verify no non-materialized live column or deferred
    // compute chain depends on a joined table other than `wc_tref_id`.
    match
      self.check_open_multi_table_split_safe(
        stage, live_cids, wc_cid, wc_tref_id, must_mat_set, span,
      ) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
    let cte_name = match self.alloc_cte_name(span) {
      Ok(n) => n
      Err(e) => return Err(e)
    }
    let q_cte = match quote_ident(cte_name, span) {
      Ok(q) => q
      Err(e) => return Err(e)
    }
    let cte_proj_cids : Array[Int32] = [wc_cid]
    for mcid in must_materialize {
      cte_proj_cids.push(mcid)
    }
    let (cte_select, cte_pos_cols, _) = match
      self.render_stage_select(
        stage,
        cte_proj_cids,
        stage.has_take,
        true,
        false,
        false,
        None,
        span,
      ) {
      Ok(triple) => triple
      Err(e) => return Err(e)
    }
    self.ctes.push({ name: cte_name, body: Select(cte_select), })
    // Outer stage reads `FROM table_k` and rebinds inherited source cols & active_tref_quals to `q_cte`.
    let next_source_cols : Map[Int32, SourceColInfo] = Map([])
    for cid, info in stage.source_cols {
      let keep = if stage.joins.is_empty() {
        true
      } else {
        match info.owner_tref_id {
          Some(tid) =>
            resolve_inlined_tref_id(tid, stage.inlined_tref_map) == wc_tref_id
          None => false
        }
      }
      if keep {
        next_source_cols.set(cid, { ..info, table_qualifier: q_cte, })
      }
    }
    for idx in 0..<must_materialize.length() {
      let mcid = must_materialize[idx]
      match cte_pos_cols[idx + 1] {
        Some(pcol) =>
          next_source_cols.set(mcid, {
            phys_name: pcol.phys_name,
            table_qualifier: q_cte,
            skip_when_wildcard_selected: true,
            owner_tref_id: Some(wc_tref_id),
          })
        None =>
          return Err(
            SqlError::new(
              InvalidIr,
              "missing physical CTE column name for materialized window cid \{mcid}",
              span,
            ),
          )
      }
    }
    let next_active_tref_quals : Map[Int32, String] = Map([])
    if stage.joins.is_empty() {
      for id, _ in stage.active_tref_quals {
        next_active_tref_quals.set(id, q_cte)
      }
    } else {
      next_active_tref_quals.set(wc_tref_id, q_cte)
    }
    let next_inlined_map : Map[Int32, Int32] = Map([])
    for k, v in stage.inlined_tref_map {
      next_inlined_map.set(k, v)
    }
    let next_inlined_remapped : Map[Int32, Bool] = Map([])
    for k, v in stage.inlined_remapped_cids {
      next_inlined_remapped.set(k, v)
    }
    let next_wcs : Map[Int32, Int32] = Map([])
    if stage.joins.is_empty() {
      for cid, tid in stage.wildcard_cids {
        next_wcs.set(cid, tid)
      }
    } else {
      next_wcs.set(wc_cid, wc_tref_id)
    }
    let next_computes : Map[Int32, @rq.Compute] = Map([])
    for cid, comp in stage.stage_computes {
      if !must_mat_set.contains(cid) && !depends_on_window(stage, cid) {
        next_computes.set(cid, comp)
      }
    }
    return Ok(
      StageState::new_from_cte(
        cte_name, q_cte, next_source_cols, next_active_tref_quals, next_inlined_map,
        next_inlined_remapped, next_wcs, next_computes, carried_sort,
      ),
    )
  }
  // Closed split: `live_cids` may be empty (e.g. `take 5 | aggregate { count this }`),
  // in which case `render_stage_select` emits a dummy `1 AS _expr_k` (or `COUNT(*) AS _expr_k`).
  let cte_name = match self.alloc_cte_name(span) {
    Ok(n) => n
    Err(e) => return Err(e)
  }
  let q_cte = match quote_ident(cte_name, span) {
    Ok(q) => q
    Err(e) => return Err(e)
  }
  let (cte_select, pos_cols, _) = match
    self.render_stage_select(
      stage,
      live_cids,
      stage.has_take,
      true,
      false,
      true,
      None,
      span,
    ) {
    Ok(triple) => triple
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
          table_qualifier: q_cte,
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
  Ok(
    StageState::new_from_cte(
      cte_name,
      q_cte,
      next_source_cols,
      Map([]),
      Map([]),
      Map([]),
      Map([]),
      Map([]),
      carried_sort,
    ),
  )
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
  let mid_wc_cids : Array[Int32] = []
  for cid in mid_cids {
    if self.is_wildcard_cid(cid) {
      mid_wc_cids.push(cid)
    }
  }
  if mid_wc_cids.length() >= 2 {
    return Err(
      SqlError::new(
        UnsupportedFeature,
        "cannot split an intermediate CTE projecting multiple table wildcards (`t1.*, t2.*`)",
        span,
        hint="close the schema with an explicit `select { ... }`",
      ),
    )
  }
  let mid_has_wc = !mid_wc_cids.is_empty()
  let open_after = self.stage_has_live_wildcard_before(
    transforms,
    sel_idx + 1,
    stage.order_by,
  )
  if mid_has_wc && open_after {
    // Open intermediate Select: split using open `*` CTE if Take or window_computes is present, else project `*` and carry computes.
    if stage.has_take || !stage.window_computes.is_empty() {
      return self.split_stage_into_cte(
        stage,
        transforms,
        sel_idx + 1,
        true,
        true,
        span,
      )
    }
    let wc_cid = mid_wc_cids[0]
    let wc_tref_id = match self.resolve_wildcard_tref_id(stage, wc_cid) {
      Some(tid) => tid
      None =>
        return Err(
          SqlError::new(
            InvalidIr,
            "wildcard cid \{wc_cid} has no owning table reference",
            span,
          ),
        )
    }
    let check_roots : Array[Int32] = mid_cids.copy()
    for cs in stage.order_by {
      check_roots.push(cs.column)
    }
    match
      self.check_open_multi_table_split_safe(
        stage,
        check_roots,
        wc_cid,
        wc_tref_id,
        Map([]),
        span,
      ) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
    let cte_name = match self.alloc_cte_name(span) {
      Ok(n) => n
      Err(e) => return Err(e)
    }
    let q_cte = match quote_ident(cte_name, span) {
      Ok(q) => q
      Err(e) => return Err(e)
    }
    let (cte_select, _, _) = match
      self.render_stage_select(
        stage,
        [wc_cid],
        false,
        true,
        false,
        false,
        None,
        span,
      ) {
      Ok(triple) => triple
      Err(e) => return Err(e)
    }
    self.ctes.push({ name: cte_name, body: Select(cte_select), })
    let next_computes : Map[Int32, @rq.Compute] = Map([])
    for cid, comp in stage.stage_computes {
      next_computes.set(cid, comp)
    }
    let next_source_cols : Map[Int32, SourceColInfo] = Map([])
    for cid, info in stage.source_cols {
      let keep = if stage.joins.is_empty() {
        true
      } else {
        match info.owner_tref_id {
          Some(tid) =>
            resolve_inlined_tref_id(tid, stage.inlined_tref_map) == wc_tref_id
          None => false
        }
      }
      if keep {
        next_source_cols.set(cid, { ..info, table_qualifier: q_cte, })
      }
    }
    let next_active_tref_quals : Map[Int32, String] = Map([])
    if stage.joins.is_empty() {
      for id, _ in stage.active_tref_quals {
        next_active_tref_quals.set(id, q_cte)
      }
    } else {
      next_active_tref_quals.set(wc_tref_id, q_cte)
    }
    let next_inlined_map : Map[Int32, Int32] = Map([])
    for k, v in stage.inlined_tref_map {
      next_inlined_map.set(k, v)
    }
    let next_inlined_remapped : Map[Int32, Bool] = Map([])
    for k, v in stage.inlined_remapped_cids {
      next_inlined_remapped.set(k, v)
    }
    let next_wcs : Map[Int32, Int32] = Map([])
    if stage.joins.is_empty() {
      for cid, tid in stage.wildcard_cids {
        next_wcs.set(cid, tid)
      }
    } else {
      next_wcs.set(wc_cid, wc_tref_id)
    }
    return Ok(
      StageState::new_from_cte(
        cte_name,
        q_cte,
        next_source_cols,
        next_active_tref_quals,
        next_inlined_map,
        next_inlined_remapped,
        next_wcs,
        next_computes,
        stage.order_by.copy(),
      ),
    )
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
  let (cte_select, pos_cols, _) = match
    self.render_stage_select(
      stage,
      proj_cids,
      stage.has_take,
      true,
      force_alias_extra,
      true,
      None,
      span,
    ) {
    Ok(triple) => triple
    Err(e) => return Err(e)
  }
  self.ctes.push({ name: cte_name, body: Select(cte_select), })
  let next_source_cols : Map[Int32, SourceColInfo] = Map([])
  let next_active_tref_quals : Map[Int32, String] = Map([])
  let next_inlined_map : Map[Int32, Int32] = Map([])
  let next_inlined_remapped : Map[Int32, Bool] = Map([])
  let next_wcs : Map[Int32, Int32] = Map([])
  if mid_has_wc {
    let wc_cid = mid_wc_cids[0]
    match self.resolve_wildcard_tref_id(stage, wc_cid) {
      Some(wc_tref_id) => {
        if stage.joins.is_empty() {
          for id, _ in stage.active_tref_quals {
            next_active_tref_quals.set(id, q_cte)
          }
          for cid, tid in stage.wildcard_cids {
            next_wcs.set(cid, tid)
          }
        } else {
          next_active_tref_quals.set(wc_tref_id, q_cte)
          next_wcs.set(wc_cid, wc_tref_id)
        }
        for k, v in stage.inlined_tref_map {
          next_inlined_map.set(k, v)
        }
        for k, v in stage.inlined_remapped_cids {
          next_inlined_remapped.set(k, v)
        }
      }
      None => ()
    }
  }
  for i in 0..<proj_cids.length() {
    let cid = proj_cids[i]
    match pos_cols[i] {
      Some(pcol) =>
        next_source_cols.set(cid, {
          phys_name: pcol.phys_name,
          table_qualifier: q_cte,
          skip_when_wildcard_selected: false,
          owner_tref_id: None,
        })
      None => ()
    }
  }
  Ok(
    StageState::new_from_cte(
      cte_name,
      q_cte,
      next_source_cols,
      next_active_tref_quals,
      next_inlined_map,
      next_inlined_remapped,
      next_wcs,
      Map([]),
      stage.order_by.copy(),
    ),
  )
}

///|
/// Render a single stage (`SELECT` / `FROM` / `JOIN` / `WHERE` / `GROUP BY` / `HAVING` / `ORDER BY` / `LIMIT`),
/// enforcing:
/// - Multi-table source qualification & `TableWildcard(q_alias)` (`q_alias.*`)
/// - B3b multi-wildcard CTE rejection (`is_cte && wc_count >= 2`)
/// - `TableDecl` wildcard deduplication (skipping unmodified columns already covered by `*`)
/// - Unique non-empty CTE column names (`_expr_N` for anonymous or colliding columns)
/// - B4.2 global aggregate guard (`COUNT(*) AS _expr_k` when `append_global_agg_guard == true`)
/// - B5 `GROUP BY` integer constant `CAST` guard
/// - B1/B2 Alias Capture protection across `GROUP BY`, `HAVING`, and `ORDER BY` (and disabling
///   bare output-alias reuse in `ORDER BY` on multi-table `JOIN` stages)
/// - B6 `allow_aggregates` context guardrails.
fn Planner::render_stage_select(
  self : Planner,
  stage : StageState,
  select_cids : Array[Int32],
  emit_order_by : Bool,
  is_cte : Bool,
  force_alias_extra_singles : Bool,
  append_global_agg_guard : Bool,
  extra_rank_proj : (String, Int32)?,
  span : @syntax.Span,
) -> Result[(SqlSelect, Array[CtePosCol?], String?), SqlError] {
  let is_multi_table = !stage.joins.is_empty()
  // Determine which owning `TableRef.id`s have a `Wildcard` selected in `select_cids`.
  let selected_wc_trefs : Map[Int32, Bool] = Map([])
  let mut select_has_wildcard = false
  let mut wc_count : Int32 = 0
  for cid in select_cids {
    if self.is_wildcard_cid(cid) {
      select_has_wildcard = true
      wc_count += 1
      match self.resolve_wildcard_tref_id(stage, cid) {
        Some(tid) => selected_wc_trefs.set(tid, true)
        None => ()
      }
    }
  }
  if is_cte && wc_count >= 2 {
    return Err(
      SqlError::new(
        UnsupportedFeature,
        "CTE cannot project multiple table wildcards (`t1.*, t2.*`)",
        span,
        hint="close the schema with an explicit `select { ... }`",
      ),
    )
  }
  let has_windows = !stage.window_computes.is_empty()
  let select_ctx = self.build_stage_expr_ctx(
    stage,
    select_cids,
    None,
    false,
    is_multi_table,
    stage.has_aggregate,
    has_windows,
  )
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
  // Track `SELECT` output aliases for `ORDER BY`/`GROUP BY`/`HAVING` alias-capture detection.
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
  if is_cte && select_cids.is_empty() && extra_rank_proj is None {
    // Row-existence CTE split (e.g. `take 5 | aggregate { count this }` or nested `group | aggregate { count this }`).
    let guard_name = self.alloc_internal_col_name(
      used_cte_names, reserved_internal_names,
    )
    let q_guard = match quote_ident(guard_name, span) {
      Ok(q) => q
      Err(e) => return Err(e)
    }
    if stage.has_aggregate && stage.group_by.is_empty() {
      items.push(Expr("COUNT(*)", Some(q_guard)))
    } else {
      items.push(Expr("1", Some(q_guard)))
    }
  }
  for cid in select_cids {
    let meta = match self.require_column_meta(cid, span) {
      Ok(m) => m
      Err(e) => return Err(e)
    }
    if self.is_wildcard_cid(cid) {
      let wc_qual : String? = match self.resolve_wildcard_tref_id(stage, cid) {
        Some(resolved_tid) => stage.active_tref_quals.get(resolved_tid)
        None => None
      }
      match wc_qual {
        None =>
          return Err(
            SqlError::new(
              InvalidIr,
              "wildcard cid \{cid} is not in scope in the current SQL stage",
              meta.span,
            ),
          )
        Some(q_alias) =>
          if is_multi_table {
            items.push(TableWildcard(q_alias))
          } else {
            items.push(Wildcard)
          }
      }
      pos_cols.push(None)
      continue
    }
    // Check if `cid` is a post-aggregate, aggregate, window, or stage scalar `Compute`.
    let comp_opt : @rq.Compute? = match stage.post_agg_computes.get(cid) {
      Some(c) => Some(c)
      None =>
        match stage.agg_computes.get(cid) {
          Some(c) => Some(c)
          None =>
            match stage.window_computes.get(cid) {
              Some(c) => Some(c)
              None => stage.stage_computes.get(cid)
            }
        }
    }
    match comp_opt {
      Some(comp) => {
        let rendered = match comp.window {
          Some(_) =>
            match render_window_compute(comp, select_ctx) {
              Ok(r) => r
              Err(e) => return Err(e)
            }
          None =>
            match render_expr(comp.expr, select_ctx) {
              Ok(r) => r
              Err(e) => return Err(e)
            }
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
            let is_redundant_alias = match (comp.window, comp.expr.kind) {
              (None, ColumnRef(_)) => rendered.sql == q_alias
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
    // Wildcard deduplication: skip unmodified CTE column already covered by the same `tref`'s `*`.
    if (!is_cte || !force_alias_extra_singles) &&
      src_info.skip_when_wildcard_selected {
      let same_tref_wc = match src_info.owner_tref_id {
        Some(tid) =>
          selected_wc_trefs.contains(
            resolve_inlined_tref_id(tid, stage.inlined_tref_map),
          )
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
    let col_expr_sql = if is_multi_table && !src_info.table_qualifier.is_empty() {
      src_info.table_qualifier + "." + q_phys
    } else {
      q_phys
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
          items.push(Expr(col_expr_sql, None))
        } else {
          items.push(Expr(col_expr_sql, Some(q_out)))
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
        items.push(Expr(col_expr_sql, None))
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
  // B4.2: inside a CTE splitting a 0-key global aggregate with no aggregate call / SString
  // in `select_cids`, append `COUNT(*) AS _expr_k` so empty and non-empty inputs yield 1 row.
  if append_global_agg_guard &&
    stage.has_aggregate &&
    stage.group_by.is_empty() &&
    !select_cids.is_empty() {
    let mut has_agg = false
    for cid in select_cids {
      if expr_contains_aggregate_or_sstring(
          { kind: ColumnRef(cid), span, },
          select_ctx.bindings,
          [],
        ) {
        has_agg = true
        break
      }
    }
    if !has_agg {
      let guard_name = self.alloc_internal_col_name(
        used_cte_names, reserved_internal_names,
      )
      let q_guard = match quote_ident(guard_name, span) {
        Ok(q) => q
        Err(e) => return Err(e)
      }
      items.push(Expr("COUNT(*)", Some(q_guard)))
    }
  }
  // Optional synthesized rank column (`ROW_NUMBER() OVER (...) AS _expr_k`) for partitioned `take`.
  let mut extra_rank_phys : String? = None
  match extra_rank_proj {
    Some((rank_sql, rank_cid)) => {
      let rank_name = self.alloc_internal_col_name(
        used_cte_names, reserved_internal_names,
      )
      let q_rank = match quote_ident(rank_name, span) {
        Ok(q) => q
        Err(e) => return Err(e)
      }
      items.push(Expr(rank_sql, Some(q_rank)))
      record_output_alias(rank_name, rank_cid)
      extra_rank_phys = Some(rank_name)
    }
    None => ()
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
  // Render `WHERE` predicates (aggregates strictly disallowed, B6).
  let where_sqls : Array[String] = []
  if !stage.wheres.is_empty() {
    let where_cids : Array[Int32] = []
    let wseen : Map[Int32, Bool] = Map([])
    for pred in stage.wheres {
      collect_expr_cids(pred, where_cids, wseen)
    }
    let where_ctx = self.build_stage_expr_ctx(
      stage,
      where_cids,
      None,
      false,
      is_multi_table,
      false,
      false,
    )
    let multiple_wheres = stage.wheres.length() > 1
    for pred in stage.wheres {
      let r = match render_expr(pred, where_ctx) {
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
  }
  // Render `GROUP BY` (aggregates disallowed B6, Alias Capture protected, integer constants CAST-wrapped B5).
  let group_by_sqls : Array[String] = []
  if !stage.group_by.is_empty() {
    let group_ctx = self.build_stage_expr_ctx(
      stage,
      stage.group_by,
      Some(select_alias_map),
      select_has_wildcard,
      is_multi_table,
      false,
      false,
    )
    let cast_int_ty = match self.dialect {
      Sqlite => "INTEGER"
      Generic => "INT"
    }
    for pcid in stage.group_by {
      let meta = match self.require_column_meta(pcid, span) {
        Ok(m) => m
        Err(e) => return Err(e)
      }
      let r = match
        render_expr({ kind: ColumnRef(pcid), span: meta.span, }, group_ctx) {
        Ok(v) => v
        Err(e) => return Err(e)
      }
      let is_const_int = resolve_inline_const_int64(pcid, group_ctx.bindings, [])
        is Some(_) ||
        is_bare_signed_int_sql(r.sql)
      let gb_sql = if is_const_int {
        "CAST(" + r.sql + " AS " + cast_int_ty + ")"
      } else {
        r.sql
      }
      group_by_sqls.push(gb_sql)
    }
  }
  // Render `HAVING` predicates (aggregates allowed, Alias Capture protected, multi-HAVING parens).
  let having_sqls : Array[String] = []
  if !stage.havings.is_empty() {
    let having_cids : Array[Int32] = []
    let hseen : Map[Int32, Bool] = Map([])
    for pred in stage.havings {
      collect_expr_cids(pred, having_cids, hseen)
    }
    let having_ctx = self.build_stage_expr_ctx(
      stage,
      having_cids,
      Some(select_alias_map),
      select_has_wildcard,
      is_multi_table,
      true,
      false,
    )
    let multiple_havings = stage.havings.length() > 1
    for pred in stage.havings {
      let r = match render_expr(pred, having_ctx) {
        Ok(v) => v
        Err(e) => return Err(e)
      }
      let h_sql = if multiple_havings && r.prec < PREC_AND {
        "(" + r.sql + ")"
      } else {
        r.sql
      }
      having_sqls.push(h_sql)
    }
  }
  // Render `ORDER BY` with full Alias Capture protection and B1 multi-table disambiguation.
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
      is_multi_table,
      stage.has_aggregate,
      has_windows,
    )
    for cs in stage.order_by {
      let meta = match self.require_column_meta(cs.column, span) {
        Ok(m) => m
        Err(e) => return Err(e)
      }
      // B1: disable bare output-alias reuse on multi-table `JOIN` stages to avoid SQLite
      // `ambiguous column name`; preserve Commit 3 single-table alias reuse otherwise.
      let mut used_alias : String? = None
      if !select_has_wildcard && !is_multi_table {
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
        joins: stage.joins.copy(),
        wheres: where_sqls,
        group_by: group_by_sqls,
        havings: having_sqls,
        order_by: order_items,
        limit: limit_sql,
      },
      pos_cols,
      extra_rank_phys,
    ),
  )
}
