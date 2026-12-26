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
  is_cross : Bool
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
/// Dialect-aware SQL pagination specification (`LIMIT`, MSSQL `TOP (N)`, or `OFFSET ... FETCH ...`).
priv enum SqlPagination {
  NoPagination
  Trailing(String)
  Top(String)
  OffsetFetch(String?, String?, Bool)
}

///|
/// A planned single-layer SQL `SELECT` statement.
priv struct SqlSelect {
  distinct_on : Array[String]
  items : Array[SqlSelectItem]
  from : String?
  joins : Array[SqlJoin]
  wheres : Array[String]
  group_by : Array[String]
  havings : Array[String]
  qualifies : Array[String]
  order_by : Array[SqlOrderItem]
  pagination : SqlPagination
}

///|
/// SQL compound set operator rendered between `SELECT` arms.
priv enum SqlSetOp {
  UnionAll
  ExceptAll
  IntersectAll
}

///|
/// Body of a CTE or top-level query.
priv enum SqlBody {
  Select(SqlSelect)
  UnionAll(Array[SqlSelect])
  /// Compound set-op query (`first <op> arm ...`) with optional compound-level
  /// `ORDER BY` / `LIMIT` (only populated for direct top-level compound queries).
  Compound(
    SqlSelect,
    Array[(SqlSetOp, SqlSelect)],
    Array[SqlOrderItem],
    SqlPagination,
  )
  RawSql(String)
}

///|
/// Static SQLite column affinity provenance used to guard closed `append` CTEs
/// against both `RealAffinity` corruption (`REAL` + `INTEGER`) and implicit-affinity regressions.
priv enum SqliteAffinityProv {
  /// Direct column from an external table `(lower_table_path, lower_col_name)`.
  ExternCol(String, String)
  /// Explicit PRQL `Cast` mapped to SQLite affinity (`"INTEGER"`, `"REAL"`, `"TEXT"`, `"NUMERIC"`, `"NONE"`).
  KnownCast(String)
  /// Pure non-`Cast` PRQL expression / literal / aggregate / window (`NONE` affinity in SQLite).
  KnownNone
  /// Unknown external/s-string/heterogeneous provenance.
  Unknown
}

///|
/// Static SQLite collation provenance used to preserve `multiSelectCollSeq` priority
/// in the unified tagged stream for SQLite multiset `remove`/`intersect`.
priv enum SqliteCollationProv {
  /// Direct column or `Cast`-of-column carrying a table/CTE collation.
  HasCollation
  /// Expression/literal carrying no explicit SQLite collation (`pColl == NULL`).
  NoCollation
  /// Scalar `SString` expression whose collation cannot be statically verified.
  OpaqueSString
}

///|
/// A planned CTE definition (`<name> AS [MATERIALIZED] (<body>)`).
priv struct SqlCte {
  name : String
  quoted_name : String
  column_aliases : Array[String]?
  body : SqlBody
  materialized : Bool
}

///|
/// Complete Anchor-split SQL compilation plan (CTEs in topological order + main query).
priv struct SqlPlan {
  ctes : Array[SqlCte]
  is_recursive : Bool
  main : SqlBody
}

///|
/// Metadata recorded per positional `Single` output slot of a materialized `TableDecl` CTE.
priv struct CtePosCol {
  phys_name : String
  projected_with_wildcard_same_name : Bool
  lost_affinity : Bool
  affinity_prov : SqliteAffinityProv
  collation_prov : SqliteCollationProv
}

///|
/// Tracks whether a CTE / stage source contains an unmaterialized `SString` on SQLite:
/// - `NoUnmatSString`: no unmaterialized `SString` upstream (or already materialized).
/// - `CoroutineUnmatSString`: produced by a live-window CTE (SQLite runs window CTEs as a
///   coroutine and never flattens/duplicates expressions in a single scan, so single-table
///   `SELECT`/`WHERE` needs no barrier; MUST materialize before `JOIN` or set-op boundaries
///   so SQLite does not restart the coroutine per outer row).
/// - `FlattenableUnmatSString`: flattenable CTE (`RelationKind::SString`, plain/aggregate/
///   `LIMIT`/`Literal` CTE); MUST materialize before weighted multi-ref, `JOIN`, or set-op CTEs.
#derive(Eq)
priv enum UnmatSStringKind {
  NoUnmatSString
  CoroutineUnmatSString
  FlattenableUnmatSString
}

///|
fn merge_unmat_sstring(
  a : UnmatSStringKind,
  b : UnmatSStringKind,
) -> UnmatSStringKind {
  match (a, b) {
    (FlattenableUnmatSString, _) | (_, FlattenableUnmatSString) =>
      FlattenableUnmatSString
    (CoroutineUnmatSString, _) | (_, CoroutineUnmatSString) =>
      CoroutineUnmatSString
    (NoUnmatSString, NoUnmatSString) => NoUnmatSString
  }
}

///|
/// Cached materialization metadata for a `TableDecl`.
priv struct MaterializedTable {
  cte_name : String
  /// Aligned 1-to-1 with `decl.relation.columns` (`None` for `Wildcard` slots).
  pos_cols : Array[CtePosCol?]
  /// Unmaterialized `SString` propagation state for SQLite branch-local materialization
  /// without mutating this shared CTE for ordinary consumers.
  unmat_sstring : UnmatSStringKind
  /// True when an open-wildcard CTE (or its upstream CTE) projects extra hidden physical
  /// columns alongside `*`, preventing unsafe open-wildcard set operations.
  wildcard_has_extra_cols : Bool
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
  /// True if this column was emitted with unary `+` in a SQLite compound `append` CTE
  /// (forbidding downstream affinity-sensitive comparisons on SQLite).
  lost_affinity : Bool
  affinity_prov : SqliteAffinityProv
  collation_prov : SqliteCollationProv
}

///|
/// Mutable planner state for one SQL stage between CTE split boundaries.
priv struct StageState {
  /// Pre-quoted `FROM` target (table path or CTE name, with optional `AS q_alias`).
  from_sql : String
  /// `JOIN` clauses accumulated in this stage.
  joins : Array[SqlJoin]
  /// True when any `JOIN ON` condition in this stage contains a raw `SString`.
  mut has_join_on_sstring : Bool
  /// Lowercased raw stage table aliases already allocated in this stage (case-insensitive dedup).
  used_stage_aliases : Map[String, Bool]
  /// Active `TableRef.id` values -> pre-quoted stage table qualifier (`e`, `d`, `table_0`).
  active_tref_quals : Map[Int32, String]
  /// Transitive map from inlined `let` `TableRef.id` -> underlying target `TableRef.id`.
  inlined_tref_map : Map[Int32, Int32]
  /// Outer `TableRef` column IDs remapped when inlining `let` `TableDecl`s (excluded from base-table shadowing checks).
  inlined_remapped_cids : Map[Int32, Bool]
  /// Active `SetOp` wildcard `cid` -> synthetic negative owning `tref_id` for post-`SetOp` column lookup.
  setop_wc_owners : Map[Int32, Int32]
  /// Mapping from inlined `SetOp` wildcard `inner_cid` -> outer `TableRef.id`s that aliased it.
  inlined_setop_trefs : Map[Int32, Array[Int32]]
  /// Unmaterialized `SString` propagation state of this stage's `FROM`/`JOIN` source.
  mut unmat_sstring_source : UnmatSStringKind
  /// Explicit `cid` -> `SourceColInfo` mappings exposed by `FROM`/`JOIN` sources.
  source_cols : Map[Int32, SourceColInfo]
  /// `cid`s representing wildcards exposed by `FROM`/`JOIN` sources, mapped to their owning `TableRef.id`.
  wildcard_cids : Map[Int32, Int32]
  /// Resolved owning `TableRef.id`s whose `*` comes from an open CTE projecting extra hidden
  /// physical columns alongside `*` (e.g. `_expr_k` rank/window/derived columns).
  wildcard_has_extra_cols : Map[Int32, Bool]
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
  /// Post-window `QUALIFY` predicates accumulated in this stage (DuckDB & BigQuery only).
  qualifies : Array[@rq.Expr]
  /// PostgreSQL `DISTINCT ON (...)` key `cid`s (populated only for top-1 partitioned `take` on Postgres).
  mut distinct_on : Array[Int32]
  /// Mandatory leftmost `ORDER BY` paired with `distinct_on` (isolated from `order_by` so it never leaks as `carried_sort`).
  mut distinct_on_order : Array[@rq.ColumnSort]
  /// Active `ORDER BY` carried in this stage.
  mut order_by : Array[@rq.ColumnSort]
  /// True if this stage establishes its own ordering instead of inheriting it.
  mut has_local_order : Bool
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
  setop_wc_owners~ : Map[Int32, Int32] = Map([]),
  inlined_setop_trefs~ : Map[Int32, Array[Int32]] = Map([]),
  unmat_sstring_source~ : UnmatSStringKind = NoUnmatSString,
  wildcard_has_extra_cols~ : Map[Int32, Bool] = Map([]),
) -> StageState {
  let used_aliases : Map[String, Bool] = Map([])
  used_aliases.set(ascii_to_lower(cte_name), true)
  {
    from_sql: q_cte,
    joins: [],
    has_join_on_sstring: false,
    used_stage_aliases: used_aliases,
    active_tref_quals,
    inlined_tref_map,
    inlined_remapped_cids,
    setop_wc_owners,
    inlined_setop_trefs,
    unmat_sstring_source,
    source_cols,
    wildcard_cids,
    wildcard_has_extra_cols,
    stage_computes,
    window_computes: Map([]),
    wheres: [],
    has_aggregate: false,
    group_by: [],
    agg_computes: Map([]),
    post_agg_computes: Map([]),
    havings: [],
    qualifies: [],
    distinct_on: [],
    distinct_on_order: [],
    order_by,
    has_local_order: false,
    take: None,
    has_take: false,
  }
}

///|
/// Return `true` when `expr` (expanding in-stage computes transitively with cycle protection
/// and DAG memoization) contains NO reference to a concrete source column — i.e., is a pure
/// constant/literal/param or raw `SString` that PostgreSQL could misinterpret as a positional
/// ordinal in `DISTINCT ON` / `ORDER BY`.
fn stage_expr_is_pure_constant(
  stage : StageState,
  expr : @rq.Expr,
  visiting : Map[Int32, Bool],
) -> Bool {
  stage_expr_is_pure_constant_memo(stage, expr, visiting, Map([]), [false])
}

///|
fn stage_expr_is_pure_constant_memo(
  stage : StageState,
  expr : @rq.Expr,
  visiting : Map[Int32, Bool],
  memo : Map[Int32, Bool],
  hit_cycle : Array[Bool],
) -> Bool {
  match expr.kind {
    ColumnRef(cid) => {
      match memo.get(cid) {
        Some(v) => return v
        None => ()
      }
      if visiting.contains(cid) {
        hit_cycle[0] = true
        return true
      }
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
          if comp.window is Some(_) || comp.is_aggregation {
            memo.set(cid, false)
            return false
          }
          let prev_cycle = hit_cycle[0]
          hit_cycle[0] = false
          visiting.set(cid, true)
          let res = stage_expr_is_pure_constant_memo(
            stage,
            comp.expr,
            visiting,
            memo,
            hit_cycle,
          )
          visiting.remove(cid)
          if !hit_cycle[0] {
            memo.set(cid, res)
          }
          hit_cycle[0] = prev_cycle || hit_cycle[0]
          res
        }
        None => false
      }
    }
    Literal(_) | Param(_) | SString(_) => true
    Unary(_, inner) | Cast(inner, _) =>
      stage_expr_is_pure_constant_memo(stage, inner, visiting, memo, hit_cycle)
    Binary(_, l, r) =>
      stage_expr_is_pure_constant_memo(stage, l, visiting, memo, hit_cycle) &&
      stage_expr_is_pure_constant_memo(stage, r, visiting, memo, hit_cycle)
    BuiltinCall(_, args) | Array(args) => {
      for a in args {
        if !stage_expr_is_pure_constant_memo(
            stage, a, visiting, memo, hit_cycle,
          ) {
          return false
        }
      }
      true
    }
    Case(branches, otherwise) => {
      for br in branches {
        let (c, v) = br
        if !stage_expr_is_pure_constant_memo(
            stage, c, visiting, memo, hit_cycle,
          ) ||
          !stage_expr_is_pure_constant_memo(stage, v, visiting, memo, hit_cycle) {
          return false
        }
      }
      match otherwise {
        Some(o) =>
          stage_expr_is_pure_constant_memo(stage, o, visiting, memo, hit_cycle)
        None => true
      }
    }
    FString(parts) => {
      for p in parts {
        match p {
          Literal(_) => ()
          Expr(e, _) =>
            if !stage_expr_is_pure_constant_memo(
                stage, e, visiting, memo, hit_cycle,
              ) {
              return false
            }
        }
      }
      true
    }
    Range(s_opt, e_opt) => {
      let s_const = match s_opt {
        Some(s) =>
          stage_expr_is_pure_constant_memo(stage, s, visiting, memo, hit_cycle)
        None => true
      }
      let e_const = match e_opt {
        Some(e) =>
          stage_expr_is_pure_constant_memo(stage, e, visiting, memo, hit_cycle)
        None => true
      }
      s_const && e_const
    }
  }
}

///|
fn stage_cid_is_pure_constant(
  stage : StageState,
  cid : Int32,
  span : @syntax.Span,
) -> Bool {
  stage_expr_is_pure_constant(stage, { kind: ColumnRef(cid), span, }, Map([]))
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
  dialect : Dialect,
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
  match quote_ident(raw_alias, dialect, span) {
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
  policy : SqlPolicy
  open_output_policy : OpenOutputPolicy
  budget : RenderBudget
  /// Lowercased last segments of all `ExternRef` tables to prevent SQLite `circular reference`.
  reserved_table_names : Map[String, Bool]
  ctes : Array[SqlCte]
  mut has_recursive_cte : Bool
  mut next_cte_idx : Int32
  mut next_expr_idx : Int32
  /// Monotonically decreasing negative synthetic column IDs (`-1`, `-2`, ...) for internal rank columns.
  mut next_synth_cid : Int32
  /// Monotonically decreasing negative synthetic `TableRef.id`s (`-1`, `-2`, ...) for `SetOp` wildcard owners.
  mut next_synth_tref_id : Int32
  /// Memoized cache for cycle-safe `is_wildcard_cid`.
  is_wc_cache : Map[Int32, Bool]
  /// Cached CTEs for `TableDecl.id` when `force_alias_extra_singles == false`.
  materialized_open : Map[Int32, MaterializedTable]
  /// Cached CTEs for `TableDecl.id` when `allow_drop_trailing_sort == true` on a table
  /// with an unconsumed trailing `sort` (e.g. named `let` reused as a `loop` base).
  materialized_drop_sort : Map[Int32, MaterializedTable]
  /// Cached CTEs for `TableDecl.id` when `force_alias_extra_singles == true` (closed consumers).
  materialized_closed : Map[Int32, MaterializedTable]
  /// Active `TableDecl.id` stack to reject cyclic `TableDecl` graphs in malformed IR.
  active_table_decls : Array[Int32]
  /// Statically known floating-point column IDs computed once across the entire `@rq.Query`
  /// (covering literals, casts, float builtins/ops, CTEs, `Literal` tables, `let`s, joins, set-ops, and loops).
  known_float_cids : Map[Int32, Bool]
  /// Column IDs whose origin transitively depends on an opaque raw `SString` expression
  /// (used on `Mssql`/`Oracle` to forbid 2-eval 3-valued scalarization even across unmaterialized CTEs).
  sstring_source_cids : Map[Int32, Bool]
  /// Column IDs statically classified for Oracle `as bool` validation (propagated across CTEs, `Literal` tables, `let`s, joins, set-ops, windows, and loops).
  non_numeric_cids : Map[Int32, OracleStaticType]
  /// Track ClickHouse query-level `SETTINGS join_use_nulls = 1` vs cross-table non-equi `INNER JOIN` conflicts.
  mut has_ch_outer_join : Bool
  mut ch_non_equi_join_span : @syntax.Span?
  /// Private planner execution dependencies for live `std.rank`/`std.rank_dense` computes:
  /// `rank_cid -> window_cids` that must execute in a preceding SQL CTE stage (preserving
  /// inner window runtime errors while never leaking into SQL `RANK()` args or lineage).
  rank_exec_deps : Map[Int32, Array[Int32]]
}

///|
fn Planner::new(
  query : @rq.Query,
  dialect : Dialect,
  limits : @rq.CompileLimits,
  policy~ : SqlPolicy = SqlPolicy::default(),
  open_output_policy~ : OpenOutputPolicy = OpenOutputPolicy::default(),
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
    policy,
    open_output_policy,
    budget: RenderBudget::new(limits),
    reserved_table_names: reserved,
    ctes: [],
    has_recursive_cte: false,
    next_cte_idx: 0,
    next_expr_idx: 0,
    next_synth_cid: -1,
    next_synth_tref_id: -1,
    is_wc_cache: Map([]),
    materialized_open: Map([]),
    materialized_drop_sort: Map([]),
    materialized_closed: Map([]),
    active_table_decls: [],
    known_float_cids: compute_known_float_cids(query),
    sstring_source_cids: compute_sstring_cids(query),
    non_numeric_cids: compute_non_numeric_cids(query),
    has_ch_outer_join: false,
    ch_non_equi_join_span: None,
    rank_exec_deps: Map([]),
  }
}

///|
/// Quote a SQL identifier using the planner's target `dialect`.
fn Planner::quote_ident(
  self : Planner,
  name : String,
  span : @syntax.Span,
) -> Result[String, SqlError] {
  quote_ident(name, self.dialect, span)
}

///|
/// Quote a dotted SQL table path using the planner's target `dialect`.
fn Planner::quote_table_path(
  self : Planner,
  parts : Array[String],
  span : @syntax.Span,
) -> Result[String, SqlError] {
  quote_table_path(parts, self.dialect, span)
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
/// Quote a CTE name for the planner's target dialect and append a `SqlCte`.
fn Planner::push_cte(
  self : Planner,
  name : String,
  body : SqlBody,
  materialized : Bool,
  span : @syntax.Span,
  column_aliases~ : Array[String]? = None,
) -> Result[Unit, SqlError] {
  let quoted_name = match self.quote_ident(name, span) {
    Ok(q) => q
    Err(e) => return Err(e)
  }
  self.ctes.push({ name, quoted_name, column_aliases, body, materialized, })
  Ok(())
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
/// Allocate a fresh non-colliding MoonPRQL-private internal column alias `_mp_expr_N`
/// for open-wildcard (`*`) CTE isolation, preventing collisions with `_expr_0`/`_expr_1`
/// columns commonly present in upstream PRQL-generated base tables.
fn Planner::alloc_open_cte_col_name(
  self : Planner,
  used_lower : Map[String, Bool],
  reserved_lower : Map[String, Bool],
) -> String {
  while true {
    let candidate = "_mp_expr_" + self.next_expr_idx.to_string()
    self.next_expr_idx += 1
    if !used_lower.contains(candidate) && !reserved_lower.contains(candidate) {
      used_lower.set(candidate, true)
      return candidate
    }
  }
  "_mp_expr_0"
}

///|
/// Allocate a fresh negative synthetic column id (`-1`, `-2`, ...) for internal CTE rank projections.
fn Planner::alloc_synth_cid(self : Planner) -> Int32 {
  let cid = self.next_synth_cid
  self.next_synth_cid -= 1
  cid
}

///|
/// Allocate a fresh negative synthetic `TableRef.id` (`-1`, `-2`, ...) owning a `SetOp` wildcard CTE.
fn Planner::alloc_synth_tref_id(self : Planner) -> Int32 {
  let tid = self.next_synth_tref_id
  self.next_synth_tref_id -= 1
  tid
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
/// Detect the earliest pair of distinct visible output column names whose
/// SQLite ASCII-case-folded identifier keys are equal. Anonymous slots
/// (`Single(None)`), wildcards, and exact duplicate names are left to the
/// existing duplicate-alias conventions.
fn find_sqlite_final_output_collision(
  columns : Array[@rq.RelationColumn],
) -> (String, String, Int32)? {
  let seen : Map[String, String] = Map([])
  for i in 0..<columns.length() {
    match columns[i] {
      Single(Some(name)) if !name.is_empty() => {
        let key = ascii_to_lower(name)
        match seen.get(key) {
          Some(prev) => if prev != name { return Some((prev, name, i)) }
          None => seen.set(key, name)
        }
      }
      _ => ()
    }
  }
  None
}

///|
/// Find the earliest case-folded name collision in a visible-output name list.
fn find_visible_name_collision(
  names : Array[(String, Int32)],
) -> (String, String, Int32)? {
  let seen : Map[String, String] = Map([])
  for pair in names {
    let (name, slot_idx) = pair
    let key = ascii_to_lower(name)
    match seen.get(key) {
      Some(prev) => if prev != name { return Some((prev, name, slot_idx)) }
      None => seen.set(key, name)
    }
  }
  None
}

///|
/// Append a non-empty known field name when not already present (exact logical
/// name dedup; SQLite ASCII folding is applied only by the final collision check).
fn add_known_field_name(out : Array[String], name : String) -> Unit {
  if name.is_empty() {
    return
  }
  for existing in out {
    if existing == name {
      return
    }
  }
  out.push(name)
}

///|
fn add_known_field_names(out : Array[String], names : Array[String]) -> Unit {
  for name in names {
    add_known_field_name(out, name)
  }
}

///|
/// Known columns materialized directly on one physical relation instance
/// `(table_id, table_ref_id)` in the root RQ column registry.
fn Planner::direct_instance_column_names(
  self : Planner,
  tid : Int32,
  tref_id : Int32,
) -> Array[String] {
  let out : Array[String] = []
  for meta in self.query.columns {
    match meta.origin {
      TableColumn(t, r, col_name) if t == tid && r == tref_id =>
        add_known_field_name(out, col_name)
      _ => ()
    }
  }
  out
}

///|
/// Known visible field names of a wildcard instance `(tid, tref_id)`: direct
/// materialized columns on that instance plus the wildcard schema exported by
/// the referenced `TableDecl` (recursively across LET/relation-export
/// boundaries). `inst_cache` is keyed by `(tid, tref_id)` and `cid_cache` by
/// wildcard column id so distinct instances never share cached results; the
/// `visiting` set bounds recursive/cyclic `TableDecl` graphs (e.g. `loop`).
fn Planner::known_wildcard_instance_field_names(
  self : Planner,
  tid : Int32,
  tref_id : Int32,
  inst_cache : Map[String, Array[String]],
  cid_cache : Map[Int32, Array[String]],
  visiting : Map[String, Bool],
) -> Array[String] {
  let key = "inst:\{tid}:\{tref_id}"
  match inst_cache.get(key) {
    Some(cached) => return cached.copy()
    None => ()
  }
  let direct = self.direct_instance_column_names(tid, tref_id)
  if visiting.contains(key) {
    return direct
  }
  visiting.set(key, true)
  let result : Array[String] = []
  add_known_field_names(result, direct)
  match self.query.table_decl(tid) {
    Some(decl) =>
      match decl.relation.kind {
        Pipeline(transforms) =>
          if transforms.length() > 0 {
            match transforms[transforms.length() - 1] {
              Select(cids) if cids.length() == decl.relation.columns.length() =>
                for i in 0..<decl.relation.columns.length() {
                  match decl.relation.columns[i] {
                    Wildcard => {
                      let inner = self.known_wildcard_cid_field_names(
                        cids[i],
                        inst_cache,
                        cid_cache,
                        visiting,
                      )
                      add_known_field_names(result, inner)
                    }
                    _ => ()
                  }
                }
              _ => ()
            }
          }
        Loop(initial_tref, _self_ref, step) => {
          // Open recursive `loop` output wildcards come from the initial
          // relation's wildcard schema plus the step's selected wildcard
          // branch. Resolve both through their own instance/cid identities;
          // the `visiting` guard breaks the self-reference cycle (returning
          // only the direct columns already bound on the self-ref instance).
          let init_wc_cids : Array[Int32] = []
          for pair in initial_tref.columns {
            let (rc, cid) = pair
            match rc {
              Wildcard => init_wc_cids.push(cid)
              _ => ()
            }
          }
          let step_last_cids : Array[Int32] = []
          if step.length() > 0 {
            match step[step.length() - 1] {
              Select(cids) =>
                for cid in cids {
                  step_last_cids.push(cid)
                }
              _ => ()
            }
          }
          let mut wc_ord = 0
          for i in 0..<decl.relation.columns.length() {
            match decl.relation.columns[i] {
              Wildcard => {
                if wc_ord < init_wc_cids.length() {
                  add_known_field_names(
                    result,
                    self.known_wildcard_cid_field_names(
                      init_wc_cids[wc_ord],
                      inst_cache,
                      cid_cache,
                      visiting,
                    ),
                  )
                }
                if i < step_last_cids.length() {
                  add_known_field_names(
                    result,
                    self.known_wildcard_cid_field_names(
                      step_last_cids[i],
                      inst_cache,
                      cid_cache,
                      visiting,
                    ),
                  )
                }
                wc_ord += 1
              }
              _ => ()
            }
          }
        }
        _ => ()
      }
    None => ()
  }
  visiting.remove(key)
  inst_cache.set(key, result)
  result
}

///|
/// Known visible field names exposed by one wildcard column id: resolves
/// `TableWildcard` through the table-declaration export chain, unions both
/// branches of `append` and both loop branches (`LoopCol`), and bounds cycles
/// through `visiting`. Unknown columns never appear here.
fn Planner::known_wildcard_cid_field_names(
  self : Planner,
  cid : Int32,
  inst_cache : Map[String, Array[String]],
  cid_cache : Map[Int32, Array[String]],
  visiting : Map[String, Bool],
) -> Array[String] {
  match cid_cache.get(cid) {
    Some(cached) => return cached.copy()
    None => ()
  }
  let key = "cid:\{cid}"
  if visiting.contains(key) {
    return []
  }
  visiting.set(key, true)
  let result : Array[String] = []
  match self.query.column_meta(cid) {
    Some(meta) =>
      match meta.origin {
        TableWildcard(tid, tref_id) => {
          let names = self.known_wildcard_instance_field_names(
            tid, tref_id, inst_cache, cid_cache, visiting,
          )
          add_known_field_names(result, names)
        }
        SetOp(kind, left, right) => {
          let left_names = self.known_wildcard_cid_field_names(
            left, inst_cache, cid_cache, visiting,
          )
          add_known_field_names(result, left_names)
          match kind {
            Append => {
              let right_names = self.known_wildcard_cid_field_names(
                right, inst_cache, cid_cache, visiting,
              )
              add_known_field_names(result, right_names)
            }
            _ => ()
          }
        }
        LoopCol(initial, step) => {
          let initial_names = self.known_wildcard_cid_field_names(
            initial, inst_cache, cid_cache, visiting,
          )
          add_known_field_names(result, initial_names)
          let step_names = self.known_wildcard_cid_field_names(
            step, inst_cache, cid_cache, visiting,
          )
          add_known_field_names(result, step_names)
        }
        _ => ()
      }
    None => ()
  }
  visiting.remove(key)
  cid_cache.set(cid, result)
  result
}

///|
/// Expand final wildcard slots with known visible column names propagated
/// through table-declaration / LET relation export chains (per-instance
/// `(table_id, table_ref_id)` identity, no global same-name scan). Explicit
/// overwritten/renamed/removed fields are represented only by the actual
/// export graph: removed wildcards produce no entries, renamed columns appear
/// under their new exported names, and truly unknown columns remain an
/// explicit Batch 1D static guarantee boundary and are not fabricated.
fn Planner::collect_final_visible_names_with_wildcards(
  self : Planner,
) -> Array[(String, Int32)] {
  let out : Array[(String, Int32)] = []
  let rel_cols = self.query.relation.columns
  let last_cids_opt : Array[Int32]? = match self.query.relation.kind {
    Pipeline(trs) =>
      if trs.length() > 0 {
        match trs[trs.length() - 1] {
          Select(cids) if cids.length() == rel_cols.length() => Some(cids)
          _ => None
        }
      } else {
        None
      }
    _ => None
  }
  let inst_cache : Map[String, Array[String]] = Map([])
  let cid_cache : Map[Int32, Array[String]] = Map([])
  let visiting : Map[String, Bool] = Map([])
  for i in 0..<rel_cols.length() {
    match rel_cols[i] {
      Single(Some(name)) if !name.is_empty() => out.push((name, i))
      Wildcard =>
        match last_cids_opt {
          Some(cids) => {
            let names = self.known_wildcard_cid_field_names(
              cids[i],
              inst_cache,
              cid_cache,
              visiting,
            )
            for name in names {
              out.push((name, i))
            }
          }
          None => ()
        }
      _ => ()
    }
  }
  out
}

///|
/// Best-effort source span for a final output slot (the resolved `Select`
/// column metadata span when the root relation is a pipeline, else the
/// relation span).
fn Planner::final_output_slot_span(
  self : Planner,
  slot_idx : Int32,
) -> @syntax.Span {
  match self.query.relation.kind {
    Pipeline(trs) =>
      if trs.length() > 0 {
        match trs[trs.length() - 1] {
          Select(cids) =>
            if cids.length() == self.query.relation.columns.length() &&
              slot_idx >= 0 &&
              slot_idx < cids.length() {
              match self.query.column_meta(cids[slot_idx]) {
                Some(meta) => meta.span
                None => self.query.relation.span
              }
            } else {
              self.query.relation.span
            }
          _ => self.query.relation.span
        }
      } else {
        self.query.relation.span
      }
    _ => self.query.relation.span
  }
}

///|
/// Best-effort label for an open wildcard column's source relation, used only
/// in strict open-output diagnostics (never affects generated SQL).
fn Planner::open_wildcard_source_label(self : Planner, cid : Int32) -> String {
  match self.query.column_meta(cid) {
    Some(meta) =>
      match meta.origin {
        TableWildcard(tid, _) =>
          match self.query.table_decl(tid) {
            Some(decl) =>
              match decl.relation.kind {
                ExternRef(parts) =>
                  if parts.length() > 0 {
                    parts[parts.length() - 1] + ".*"
                  } else {
                    "open wildcard"
                  }
                _ => "open wildcard"
              }
            None => "open wildcard"
          }
        _ => "open wildcard"
      }
    None => "open wildcard"
  }
}

///|
/// Strict open-output safety check: when enabled, a final output that keeps an
/// open wildcard while adding explicit business output columns (or exposing two
/// independent open wildcards) cannot prove name uniqueness and is rejected
/// with a dedicated diagnostic. Pure open passthrough and closed projections
/// remain allowed; existing deterministic diagnostics take priority because
/// they are raised before this check.
fn Planner::check_strict_open_output(self : Planner) -> Result[Unit, SqlError] {
  if !self.open_output_policy.strict_open_outputs {
    return Ok(())
  }
  let rel_cols = self.query.relation.columns
  let last_cids_opt : Array[Int32]? = match self.query.relation.kind {
    Pipeline(trs) =>
      if trs.length() > 0 {
        match trs[trs.length() - 1] {
          Select(cids) if cids.length() == rel_cols.length() => Some(cids)
          _ => None
        }
      } else {
        None
      }
    _ => None
  }
  let wc_keys : Array[String] = []
  let wc_labels : Array[String] = []
  let wc_spans : Array[@syntax.Span] = []
  let named : Array[(String, @syntax.Span)] = []
  for i in 0..<rel_cols.length() {
    match rel_cols[i] {
      Wildcard => {
        let mut key = "slot:\{i}"
        let mut label = "open wildcard"
        let mut span = self.final_output_slot_span(i)
        match last_cids_opt {
          Some(cids) => {
            let cid = cids[i]
            key = "cid:\{cid}"
            label = self.open_wildcard_source_label(cid)
            match self.query.column_meta(cid) {
              Some(meta) => span = meta.span
              None => ()
            }
          }
          None => ()
        }
        let mut seen = false
        for existing in wc_keys {
          if existing == key {
            seen = true
          }
        }
        if !seen {
          wc_keys.push(key)
          wc_labels.push(label)
          wc_spans.push(span)
        }
      }
      Single(name_opt) => {
        let nm = match name_opt {
          Some(n) if !n.is_empty() => n
          _ => "<anonymous>"
        }
        named.push((nm, self.final_output_slot_span(i)))
      }
    }
  }
  if wc_keys.is_empty() {
    return Ok(())
  }
  if named.length() > 0 {
    let (name, span) = named[0]
    let label = wc_labels[0]
    return Err(
      SqlError::new(
        UnprovenOpenOutput,
        "cannot prove output name uniqueness on target \{self.dialect.as_str()} in strict open-output mode: open wildcard output '\{label}' may contain a hidden field that collides with explicit output column '\{name}' because the relation's complete field set is unknown",
        span,
        hint="supply the relation schema with `--schema-json`, close the projection with an explicit column list, or disable `--strict-open-outputs`",
      ),
    )
  }
  if wc_keys.length() >= 2 {
    return Err(
      SqlError::new(
        UnprovenOpenOutput,
        "cannot prove output name uniqueness on target \{self.dialect.as_str()} in strict open-output mode: open wildcard outputs '\{wc_labels[0]}' and '\{wc_labels[1]}' may expose hidden columns with the same name because their complete field sets are unknown",
        wc_spans[1],
        hint="supply the relation schema with `--schema-json`, close the projection with an explicit column list, or disable `--strict-open-outputs`",
      ),
    )
  }
  Ok(())
}

///|
/// Entry point: plan the root `@rq.Query` into a `SqlPlan`.
fn Planner::plan_query(self : Planner) -> Result[SqlPlan, SqlError] {
  let main_body = match self.plan_relation(self.query.relation, false) {
    Ok(b) => b
    Err(e) => return Err(e)
  }
  if self.dialect == Sqlite {
    let collision = match
      find_sqlite_final_output_collision(self.query.relation.columns) {
      Some(c) => Some(c)
      None =>
        find_visible_name_collision(
          self.collect_final_visible_names_with_wildcards(),
        )
    }
    match collision {
      Some((first, second, slot_idx)) => {
        let span = self.final_output_slot_span(slot_idx)
        return Err(
          SqlError::new(
            TargetIdentifierCollision,
            "SQLite cannot expose both '\{first}' and '\{second}' as independently addressable output columns for target \{self.dialect.as_str()} because SQLite compares identifiers ASCII case-insensitively",
            span,
            hint="use distinct output aliases for '\{first}' and '\{second}' (rename one column explicitly)",
          ),
        )
      }
      None => ()
    }
  }
  if self.dialect == Clickhouse && self.has_ch_outer_join {
    match self.ch_non_equi_join_span {
      Some(bad_span) =>
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "ClickHouse query combining an outer join (`SETTINGS join_use_nulls = 1`) with a cross-table non-equality `JOIN ON` in the same query is not supported",
            bad_span,
            hint="apply cross-table inequalities in a `filter` after an equality `join`, or separate the queries",
          ),
        )
      None => ()
    }
  }
  match self.check_strict_open_output() {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  Ok({ ctes: self.ctes, is_recursive: self.has_recursive_cte, main: main_body, })
}

///|
/// Plan a standalone `@rq.Relation` (either as the top-level query or as a CTE body).
fn Planner::plan_relation(
  self : Planner,
  rel : @rq.Relation,
  is_cte : Bool,
) -> Result[SqlBody, SqlError] {
  match rel.kind {
    Loop(initial_tref, self_ref, step) => {
      let mat = match
        self.materialize_loop_table_decl(
          None,
          rel.columns,
          initial_tref,
          self_ref,
          step,
          rel.span,
        ) {
        Ok(m) => m
        Err(e) => return Err(e)
      }
      let q_cte = match self.quote_ident(mat.cte_name, rel.span) {
        Ok(q) => q
        Err(e) => return Err(e)
      }
      let items : Array[SqlSelectItem] = []
      if rel.columns.length() == 1 && rel.columns[0] == Wildcard {
        items.push(Wildcard)
      } else {
        for idx in 0..<mat.pos_cols.length() {
          match mat.pos_cols[idx] {
            Some(pcol) => {
              let q_phys = match self.quote_ident(pcol.phys_name, rel.span) {
                Ok(q) => q
                Err(e) => return Err(e)
              }
              let alias_opt : String? = if idx < rel.columns.length() {
                match rel.columns[idx] {
                  Single(Some(orig)) if !orig.is_empty() &&
                    orig != pcol.phys_name =>
                    match self.quote_ident(orig, rel.span) {
                      Ok(q) => Some(q)
                      Err(e) => return Err(e)
                    }
                  _ => None
                }
              } else {
                None
              }
              items.push(Expr(q_phys, alias_opt))
            }
            None => items.push(Wildcard)
          }
        }
      }
      Ok(
        Select({
          distinct_on: [],
          items,
          from: Some(q_cte),
          joins: [],
          wheres: [],
          group_by: [],
          havings: [],
          qualifies: [],
          order_by: [],
          pagination: NoPagination,
        }),
      )
    }
    ExternRef(parts) => {
      let from_sql = match self.quote_table_path(parts, rel.span) {
        Ok(q) => q
        Err(e) => return Err(e)
      }
      Ok(
        Select({
          distinct_on: [],
          items: [Wildcard],
          from: Some(from_sql),
          joins: [],
          wheres: [],
          group_by: [],
          havings: [],
          qualifies: [],
          order_by: [],
          pagination: NoPagination,
        }),
      )
    }
    Literal(col_names, rows) =>
      self.build_literal_union_all(col_names, rows, is_cte, rel.span)
    SString(parts) => self.build_sstring_body(parts, rel.span)
    Pipeline(transforms) =>
      match self.plan_pipeline(transforms, rel.span, is_cte, false) {
        Ok((body, _, _, _, _)) => Ok(body)
        Err(e) => Err(e)
      }
  }
}
