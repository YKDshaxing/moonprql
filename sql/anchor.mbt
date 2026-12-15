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
/// Return `true` when `expr` (expanding in-stage computes transitively with cycle protection)
/// contains NO reference to a concrete source column — i.e., is a pure constant/literal/param
/// or raw `SString` that PostgreSQL could misinterpret as a positional ordinal in `DISTINCT ON` / `ORDER BY`.
fn stage_expr_is_pure_constant(
  stage : StageState,
  expr : @rq.Expr,
  visiting : Map[Int32, Bool],
) -> Bool {
  match expr.kind {
    ColumnRef(cid) => {
      if visiting.contains(cid) {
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
            return false
          }
          visiting.set(cid, true)
          let res = stage_expr_is_pure_constant(stage, comp.expr, visiting)
          visiting.remove(cid)
          res
        }
        None => false
      }
    }
    Literal(_) | Param(_) | SString(_) => true
    Unary(_, inner) | Cast(inner, _) =>
      stage_expr_is_pure_constant(stage, inner, visiting)
    Binary(_, l, r) =>
      stage_expr_is_pure_constant(stage, l, visiting) &&
      stage_expr_is_pure_constant(stage, r, visiting)
    BuiltinCall(_, args) | Array(args) => {
      for a in args {
        if !stage_expr_is_pure_constant(stage, a, visiting) {
          return false
        }
      }
      true
    }
    Case(branches, otherwise) => {
      for br in branches {
        let (c, v) = br
        if !stage_expr_is_pure_constant(stage, c, visiting) ||
          !stage_expr_is_pure_constant(stage, v, visiting) {
          return false
        }
      }
      match otherwise {
        Some(o) => stage_expr_is_pure_constant(stage, o, visiting)
        None => true
      }
    }
    FString(parts) => {
      for p in parts {
        match p {
          Literal(_) => ()
          Expr(e, _) =>
            if !stage_expr_is_pure_constant(stage, e, visiting) {
              return false
            }
        }
      }
      true
    }
    Range(s_opt, e_opt) => {
      let s_const = match s_opt {
        Some(s) => stage_expr_is_pure_constant(stage, s, visiting)
        None => true
      }
      let e_const = match e_opt {
        Some(e) => stage_expr_is_pure_constant(stage, e, visiting)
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
/// Collect all `TableRef`s and `Compute`s from a relation tree for static float-provenance analysis.
fn collect_relation_float_sources(
  rel : @rq.Relation,
  trefs : Array[@rq.TableRef],
  computes : Array[@rq.Compute],
) -> Unit {
  match rel.kind {
    Pipeline(trs) =>
      for tr in trs {
        match tr {
          From(tref) | Join(_, tref, _, _) | SetOp(_, tref, _, _) =>
            trefs.push(tref)
          Compute(comp) => computes.push(comp)
          _ => ()
        }
      }
    Loop(init_tref, self_ref, step_trs) => {
      trefs.push(init_tref)
      trefs.push(self_ref)
      for tr in step_trs {
        match tr {
          From(tref) | Join(_, tref, _, _) | SetOp(_, tref, _, _) =>
            trefs.push(tref)
          Compute(comp) => computes.push(comp)
          _ => ()
        }
      }
    }
    _ => ()
  }
}

///|
/// Bounded fixed-point analysis computing every `cid` in `query` that is statically floating-point.
fn compute_known_float_cids(query : @rq.Query) -> Map[Int32, Bool] {
  let known : Map[Int32, Bool] = Map([])
  let empty_bindings : Map[Int32, ColBinding] = Map([])
  let trefs : Array[@rq.TableRef] = []
  let computes : Array[@rq.Compute] = []
  collect_relation_float_sources(query.relation, trefs, computes)
  for decl in query.tables {
    collect_relation_float_sources(decl.relation, trefs, computes)
  }
  let max_iters : Int32 = query.columns.length() + trefs.length() + 16
  for _ in 0..<max_iters {
    let mut changed = false
    let mark = fn(cid : Int32) -> Unit {
      if !known.contains(cid) {
        known.set(cid, true)
        changed = true
      }
    }
    for comp in computes {
      if !known.contains(comp.id) &&
        expr_is_statically_float(comp.expr, empty_bindings, known, []) {
        mark(comp.id)
      }
    }
    for meta in query.columns {
      if known.contains(meta.id) {
        continue
      }
      match meta.origin {
        Computed(expr, _) =>
          if expr_is_statically_float(expr, empty_bindings, known, []) {
            mark(meta.id)
          }
        SetOp(_, l_cid, r_cid) =>
          if known.contains(l_cid) || known.contains(r_cid) {
            mark(meta.id)
          }
        LoopCol(base_cid, step_cid) =>
          if known.contains(base_cid) || known.contains(step_cid) {
            mark(meta.id)
          }
        TableColumn(decl_id, _, col_name) if !col_name.is_empty() =>
          match query.table_decl(decl_id) {
            Some(decl) =>
              match decl.relation.kind {
                Literal(col_names, rows) => {
                  let lower_cn = ascii_to_lower(col_name)
                  let mut match_cnt : Int32 = 0
                  let mut float_cnt : Int32 = 0
                  for j in 0..<col_names.length() {
                    if ascii_to_lower(col_names[j]) == lower_cn {
                      match_cnt += 1
                      for row in rows {
                        if j < row.length() &&
                          expr_is_statically_float(
                            row[j],
                            empty_bindings,
                            known,
                            [],
                          ) {
                          float_cnt += 1
                          break
                        }
                      }
                    }
                  }
                  if match_cnt > 0 && float_cnt == match_cnt {
                    mark(meta.id)
                  }
                }
                Pipeline(trs) if !trs.is_empty() =>
                  match trs[trs.length() - 1] {
                    Select(sel_cids) => {
                      let lower_cn = ascii_to_lower(col_name)
                      let mut match_cnt : Int32 = 0
                      let mut float_cnt : Int32 = 0
                      for scid in sel_cids {
                        match query.column_meta(scid) {
                          Some(sm) =>
                            match sm.name {
                              Some(sn) if ascii_to_lower(sn) == lower_cn => {
                                match_cnt += 1
                                if known.contains(scid) {
                                  float_cnt += 1
                                }
                              }
                              _ => ()
                            }
                          None => ()
                        }
                      }
                      if match_cnt > 0 && float_cnt == match_cnt {
                        mark(meta.id)
                      }
                    }
                    _ => ()
                  }
                _ => ()
              }
            None => ()
          }
        _ => ()
      }
    }
    for tref in trefs {
      match query.table_decl(tref.source) {
        Some(decl) =>
          match decl.relation.kind {
            Literal(col_names, rows) => {
              let limit = if col_names.length() < tref.columns.length() {
                col_names.length()
              } else {
                tref.columns.length()
              }
              for j in 0..<limit {
                let (_, cid) = tref.columns[j]
                if !known.contains(cid) {
                  for row in rows {
                    if j < row.length() &&
                      expr_is_statically_float(row[j], empty_bindings, known, []) {
                      mark(cid)
                      break
                    }
                  }
                }
              }
            }
            Pipeline(trs) if !trs.is_empty() =>
              match trs[trs.length() - 1] {
                Select(sel_cids) => {
                  let limit = if sel_cids.length() < tref.columns.length() {
                    sel_cids.length()
                  } else {
                    tref.columns.length()
                  }
                  for j in 0..<limit {
                    let (_, cid) = tref.columns[j]
                    if known.contains(sel_cids[j]) {
                      mark(cid)
                    }
                  }
                }
                _ => ()
              }
            Loop(init_tref, self_ref, step_trs) => {
              let step_sel : Array[Int32] = if !step_trs.is_empty() {
                match step_trs[step_trs.length() - 1] {
                  Select(cids) => cids
                  _ => []
                }
              } else {
                []
              }
              for j in 0..<tref.columns.length() {
                let (_, out_cid) = tref.columns[j]
                let base_f = j < init_tref.columns.length() &&
                  known.contains(init_tref.columns[j].1)
                let step_f = j < step_sel.length() &&
                  known.contains(step_sel[j])
                if base_f || step_f {
                  mark(out_cid)
                  if j < self_ref.columns.length() {
                    mark(self_ref.columns[j].1)
                  }
                }
              }
            }
            _ => ()
          }
        None => ()
      }
    }
    // Also propagate root-level `RelationKind::Loop` into `self_ref` when `compile_query`
    // receives a root `Loop` relation directly without an enclosing `TableRef`.
    match query.relation.kind {
      Loop(init_tref, self_ref, step_trs) => {
        let step_sel : Array[Int32] = if !step_trs.is_empty() {
          match step_trs[step_trs.length() - 1] {
            Select(cids) => cids
            _ => []
          }
        } else {
          []
        }
        for j in 0..<self_ref.columns.length() {
          let base_f = j < init_tref.columns.length() &&
            known.contains(init_tref.columns[j].1)
          let step_f = j < step_sel.length() && known.contains(step_sel[j])
          if base_f || step_f {
            mark(self_ref.columns[j].1)
          }
        }
      }
      _ => ()
    }
    if !changed {
      break
    }
  }
  known
}

///|
/// Bounded fixed-point analysis computing every `cid` in `query` whose value transitively
/// depends on a raw `SString` expression (including across unmaterialized CTEs, `Literal`
/// tables, `let`s, joins, set-ops, windows, and loops).
fn compute_sstring_cids(query : @rq.Query) -> Map[Int32, Bool] {
  let tainted : Map[Int32, Bool] = Map([])
  let empty_bindings : Map[Int32, ColBinding] = Map([])
  let trefs : Array[@rq.TableRef] = []
  let computes : Array[@rq.Compute] = []
  collect_relation_float_sources(query.relation, trefs, computes)
  for decl in query.tables {
    collect_relation_float_sources(decl.relation, trefs, computes)
  }
  let max_iters : Int32 = query.columns.length() + trefs.length() + 16
  for _ in 0..<max_iters {
    let mut changed = false
    let mark = fn(cid : Int32) -> Unit {
      if !tainted.contains(cid) {
        tainted.set(cid, true)
        changed = true
      }
    }
    for comp in computes {
      if tainted.contains(comp.id) {
        continue
      }
      let mut has_ss = expr_contains_opaque_sstring(
        comp.expr,
        empty_bindings,
        tainted,
        [],
      )
      if !has_ss {
        match comp.window {
          Some(win) => {
            for pcid in win.partition {
              if tainted.contains(pcid) {
                has_ss = true
                break
              }
            }
            if !has_ss {
              for cs in win.sort {
                if tainted.contains(cs.column) {
                  has_ss = true
                  break
                }
              }
            }
          }
          None => ()
        }
      }
      if has_ss {
        mark(comp.id)
      }
    }
    for meta in query.columns {
      if tainted.contains(meta.id) {
        continue
      }
      match meta.origin {
        Computed(expr, _) =>
          if expr_contains_opaque_sstring(expr, empty_bindings, tainted, []) {
            mark(meta.id)
          }
        SetOp(_, l_cid, r_cid) =>
          if tainted.contains(l_cid) || tainted.contains(r_cid) {
            mark(meta.id)
          }
        LoopCol(base_cid, step_cid) =>
          if tainted.contains(base_cid) || tainted.contains(step_cid) {
            mark(meta.id)
          }
        TableColumn(decl_id, _, col_name) if !col_name.is_empty() =>
          match query.table_decl(decl_id) {
            Some(decl) =>
              match decl.relation.kind {
                Literal(col_names, rows) => {
                  let lower_cn = ascii_to_lower(col_name)
                  let mut found = false
                  for j in 0..<col_names.length() {
                    if ascii_to_lower(col_names[j]) == lower_cn {
                      for row in rows {
                        if j < row.length() &&
                          expr_contains_opaque_sstring(
                            row[j],
                            empty_bindings,
                            tainted,
                            [],
                          ) {
                          found = true
                          break
                        }
                      }
                    }
                    if found {
                      break
                    }
                  }
                  if found {
                    mark(meta.id)
                  }
                }
                Pipeline(trs) if !trs.is_empty() =>
                  match trs[trs.length() - 1] {
                    Select(sel_cids) => {
                      let lower_cn = ascii_to_lower(col_name)
                      for scid in sel_cids {
                        match query.column_meta(scid) {
                          Some(sm) =>
                            match sm.name {
                              Some(sn) if ascii_to_lower(sn) == lower_cn =>
                                if tainted.contains(scid) {
                                  mark(meta.id)
                                  break
                                }
                              _ => ()
                            }
                          None => ()
                        }
                      }
                    }
                    _ => ()
                  }
                _ => ()
              }
            None => ()
          }
        _ => ()
      }
    }
    for tref in trefs {
      match query.table_decl(tref.source) {
        Some(decl) =>
          match decl.relation.kind {
            Literal(col_names, rows) => {
              let limit = if col_names.length() < tref.columns.length() {
                col_names.length()
              } else {
                tref.columns.length()
              }
              for j in 0..<limit {
                let (_, cid) = tref.columns[j]
                if !tainted.contains(cid) {
                  for row in rows {
                    if j < row.length() &&
                      expr_contains_opaque_sstring(
                        row[j],
                        empty_bindings,
                        tainted,
                        [],
                      ) {
                      mark(cid)
                      break
                    }
                  }
                }
              }
            }
            Pipeline(trs) if !trs.is_empty() =>
              match trs[trs.length() - 1] {
                Select(sel_cids) => {
                  let limit = if sel_cids.length() < tref.columns.length() {
                    sel_cids.length()
                  } else {
                    tref.columns.length()
                  }
                  for j in 0..<limit {
                    let (_, cid) = tref.columns[j]
                    if tainted.contains(sel_cids[j]) {
                      mark(cid)
                    }
                  }
                }
                _ => ()
              }
            Loop(init_tref, self_ref, step_trs) => {
              let step_sel : Array[Int32] = if !step_trs.is_empty() {
                match step_trs[step_trs.length() - 1] {
                  Select(cids) => cids
                  _ => []
                }
              } else {
                []
              }
              for j in 0..<tref.columns.length() {
                let (_, out_cid) = tref.columns[j]
                let base_t = j < init_tref.columns.length() &&
                  tainted.contains(init_tref.columns[j].1)
                let step_t = j < step_sel.length() &&
                  tainted.contains(step_sel[j])
                if base_t || step_t {
                  mark(out_cid)
                  if j < self_ref.columns.length() {
                    mark(self_ref.columns[j].1)
                  }
                }
              }
            }
            _ => ()
          }
        None => ()
      }
    }
    match query.relation.kind {
      Loop(init_tref, self_ref, step_trs) => {
        let step_sel : Array[Int32] = if !step_trs.is_empty() {
          match step_trs[step_trs.length() - 1] {
            Select(cids) => cids
            _ => []
          }
        } else {
          []
        }
        for j in 0..<self_ref.columns.length() {
          let base_t = j < init_tref.columns.length() &&
            tainted.contains(init_tref.columns[j].1)
          let step_t = j < step_sel.length() && tainted.contains(step_sel[j])
          if base_t || step_t {
            mark(self_ref.columns[j].1)
          }
        }
      }
      _ => ()
    }
    if !changed {
      break
    }
  }
  tainted
}

///|
/// Bounded fixed-point analysis classifying every `cid` in `query` over `OracleStaticType`.
/// Unresolved `cid`s remain absent (`None` = `Bottom`) until all dependencies resolve, while
/// external table columns (`ExternRef` / `RawSql` / empty `Literal`) are pre-seeded as `Unknown`,
/// preventing premature non-monotonic classification on `DATE - date_col` across CTEs/tables.
fn compute_non_numeric_cids(query : @rq.Query) -> Map[Int32, OracleStaticType] {
  let col_types : Map[Int32, OracleStaticType] = Map([])
  let empty_bindings : Map[Int32, ColBinding] = Map([])
  let trefs : Array[@rq.TableRef] = []
  let computes : Array[@rq.Compute] = []
  collect_relation_float_sources(query.relation, trefs, computes)
  for decl in query.tables {
    collect_relation_float_sources(decl.relation, trefs, computes)
  }
  // Pre-seed columns from external tables, raw SQL relations, or empty literal tables as `Unknown`
  // so expressions referencing external columns resolve immediately without waiting for `Bottom`.
  for tref in trefs {
    let is_external_or_empty = match query.table_decl(tref.source) {
      Some(decl) =>
        match decl.relation.kind {
          ExternRef(_) | SString(_) => true
          Literal(_, rows) => rows.is_empty()
          _ => false
        }
      None => true
    }
    if is_external_or_empty {
      for pair in tref.columns {
        col_types.set(pair.1, Unknown)
      }
    }
  }
  for meta in query.columns {
    match meta.origin {
      TableColumn(decl_id, _, _) | TableWildcard(decl_id, _) => {
        let is_external_or_empty = match query.table_decl(decl_id) {
          Some(decl) =>
            match decl.relation.kind {
              ExternRef(_) | SString(_) => true
              Literal(_, rows) => rows.is_empty()
              _ => false
            }
          None => true
        }
        if is_external_or_empty {
          col_types.set(meta.id, Unknown)
        }
      }
      _ => ()
    }
  }
  let max_iters : Int32 = query.columns.length() * 2 + trefs.length() * 2 + 16
  for _ in 0..<max_iters {
    let mut changed = false
    let mark = fn(cid : Int32, kind : OracleStaticType) -> Unit {
      let merged = match col_types.get(cid) {
        None => kind
        Some(prev) => join_oracle_static_type(prev, kind)
      }
      if col_types.get(cid) != Some(merged) {
        col_types.set(cid, merged)
        changed = true
      }
    }
    for comp in computes {
      match
        classify_oracle_static_type(
          comp.expr,
          empty_bindings,
          col_types,
          [],
          false,
        ) {
        Some(k) => mark(comp.id, k)
        None => ()
      }
    }
    for meta in query.columns {
      match meta.origin {
        Computed(expr, _) =>
          match
            classify_oracle_static_type(
              expr,
              empty_bindings,
              col_types,
              [],
              false,
            ) {
            Some(k) => mark(meta.id, k)
            None => ()
          }
        SetOp(_, l_cid, r_cid) =>
          match (col_types.get(l_cid), col_types.get(r_cid)) {
            (Some(lk), Some(rk)) =>
              mark(meta.id, join_oracle_static_type(lk, rk))
            _ => ()
          }
        LoopCol(base_cid, step_cid) =>
          match (col_types.get(base_cid), col_types.get(step_cid)) {
            (Some(bk), Some(sk)) =>
              mark(meta.id, join_oracle_static_type(bk, sk))
            (Some(bk), None) => mark(meta.id, bk)
            _ => ()
          }
        TableColumn(decl_id, _, col_name) if !col_name.is_empty() =>
          match query.table_decl(decl_id) {
            Some(decl) =>
              match decl.relation.kind {
                Literal(col_names, rows) if !rows.is_empty() => {
                  let lower_cn = ascii_to_lower(col_name)
                  let mut acc : OracleStaticType? = None
                  let mut all_resolved = true
                  let mut matched = false
                  for j in 0..<col_names.length() {
                    if ascii_to_lower(col_names[j]) == lower_cn {
                      matched = true
                      for row in rows {
                        if j < row.length() {
                          match
                            classify_oracle_static_type(
                              row[j],
                              empty_bindings,
                              col_types,
                              [],
                              false,
                            ) {
                            Some(rk) =>
                              acc = match acc {
                                None => Some(rk)
                                Some(prev) =>
                                  Some(join_oracle_static_type(prev, rk))
                              }
                            None => all_resolved = false
                          }
                        }
                      }
                    }
                  }
                  if matched && all_resolved {
                    match acc {
                      Some(k) => mark(meta.id, k)
                      None => ()
                    }
                  }
                }
                Pipeline(trs) if !trs.is_empty() =>
                  match trs[trs.length() - 1] {
                    Select(sel_cids) => {
                      let lower_cn = ascii_to_lower(col_name)
                      let mut acc : OracleStaticType? = None
                      let mut all_resolved = true
                      let mut matched = false
                      for scid in sel_cids {
                        match query.column_meta(scid) {
                          Some(sm) =>
                            match sm.name {
                              Some(sn) if ascii_to_lower(sn) == lower_cn => {
                                matched = true
                                match col_types.get(scid) {
                                  Some(sk) =>
                                    acc = match acc {
                                      None => Some(sk)
                                      Some(prev) =>
                                        Some(join_oracle_static_type(prev, sk))
                                    }
                                  None => all_resolved = false
                                }
                              }
                              _ => ()
                            }
                          None => ()
                        }
                      }
                      if matched && all_resolved {
                        match acc {
                          Some(k) => mark(meta.id, k)
                          None => ()
                        }
                      }
                    }
                    _ => ()
                  }
                _ => ()
              }
            None => ()
          }
        _ => ()
      }
    }
    for tref in trefs {
      match query.table_decl(tref.source) {
        Some(decl) =>
          match decl.relation.kind {
            Literal(col_names, rows) if !rows.is_empty() => {
              let limit = if col_names.length() < tref.columns.length() {
                col_names.length()
              } else {
                tref.columns.length()
              }
              for j in 0..<limit {
                let (_, cid) = tref.columns[j]
                let mut acc : OracleStaticType? = None
                let mut all_resolved = true
                for row in rows {
                  if j < row.length() {
                    match
                      classify_oracle_static_type(
                        row[j],
                        empty_bindings,
                        col_types,
                        [],
                        false,
                      ) {
                      Some(rk) =>
                        acc = match acc {
                          None => Some(rk)
                          Some(prev) => Some(join_oracle_static_type(prev, rk))
                        }
                      None => all_resolved = false
                    }
                  }
                }
                if all_resolved {
                  match acc {
                    Some(k) => mark(cid, k)
                    None => ()
                  }
                }
              }
            }
            Pipeline(trs) if !trs.is_empty() =>
              match trs[trs.length() - 1] {
                Select(sel_cids) => {
                  let limit = if sel_cids.length() < tref.columns.length() {
                    sel_cids.length()
                  } else {
                    tref.columns.length()
                  }
                  for j in 0..<limit {
                    let (_, cid) = tref.columns[j]
                    match col_types.get(sel_cids[j]) {
                      Some(k) => mark(cid, k)
                      None => ()
                    }
                  }
                }
                _ => ()
              }
            Loop(init_tref, self_ref, step_trs) => {
              let step_sel : Array[Int32] = if !step_trs.is_empty() {
                match step_trs[step_trs.length() - 1] {
                  Select(cids) => cids
                  _ => []
                }
              } else {
                []
              }
              for j in 0..<tref.columns.length() {
                let (_, out_cid) = tref.columns[j]
                let base_k = if j < init_tref.columns.length() {
                  col_types.get(init_tref.columns[j].1)
                } else {
                  None
                }
                let step_k = if j < step_sel.length() {
                  col_types.get(step_sel[j])
                } else {
                  None
                }
                let combined = match (base_k, step_k) {
                  (Some(bk), Some(sk)) => Some(join_oracle_static_type(bk, sk))
                  (Some(bk), None) => Some(bk)
                  _ => None
                }
                match combined {
                  Some(k) => {
                    mark(out_cid, k)
                    if j < self_ref.columns.length() {
                      mark(self_ref.columns[j].1, k)
                    }
                  }
                  None => ()
                }
              }
            }
            _ => ()
          }
        None => ()
      }
    }
    match query.relation.kind {
      Loop(init_tref, self_ref, step_trs) => {
        let step_sel : Array[Int32] = if !step_trs.is_empty() {
          match step_trs[step_trs.length() - 1] {
            Select(cids) => cids
            _ => []
          }
        } else {
          []
        }
        for j in 0..<self_ref.columns.length() {
          let base_k = if j < init_tref.columns.length() {
            col_types.get(init_tref.columns[j].1)
          } else {
            None
          }
          let step_k = if j < step_sel.length() {
            col_types.get(step_sel[j])
          } else {
            None
          }
          let combined = match (base_k, step_k) {
            (Some(bk), Some(sk)) => Some(join_oracle_static_type(bk, sk))
            (Some(bk), None) => Some(bk)
            _ => None
          }
          match combined {
            Some(k) => mark(self_ref.columns[j].1, k)
            None => ()
          }
        }
      }
      _ => ()
    }
    if !changed {
      break
    }
  }
  col_types
}

///|
fn Planner::new(
  query : @rq.Query,
  dialect : Dialect,
  limits : @rq.CompileLimits,
  policy~ : SqlPolicy = SqlPolicy::default(),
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
/// Check whether `cid` refers to a `TableWildcard` or a `SetOp` wildcard
/// (`origin = SetOp(_, l, r)` with `name == None` and both sides wildcards),
/// memoized and cycle-safe against malformed hand-crafted RQ.
fn Planner::is_wildcard_cid(self : Planner, cid : Int32) -> Bool {
  match self.is_wc_cache.get(cid) {
    Some(v) => return v
    None => ()
  }
  let res = self.is_wildcard_cid_inner(cid, Map([]))
  self.is_wc_cache.set(cid, res)
  res
}

///|
fn Planner::is_wildcard_cid_inner(
  self : Planner,
  cid : Int32,
  visited : Map[Int32, Bool],
) -> Bool {
  match self.is_wc_cache.get(cid) {
    Some(v) => return v
    None => ()
  }
  if visited.contains(cid) {
    return false
  }
  match self.query.column_meta(cid) {
    Some(meta) =>
      match meta.origin {
        TableWildcard(_, _) => true
        SetOp(_, l_cid, r_cid) | LoopCol(l_cid, r_cid) =>
          match meta.name {
            None => {
              visited.set(cid, true)
              let ok = self.is_wildcard_cid_inner(l_cid, visited) &&
                self.is_wildcard_cid_inner(r_cid, visited)
              visited.remove(cid)
              ok
            }
            Some(_) => false
          }
        _ => false
      }
    None => false
  }
}

///|
/// Validate that `SetOp` column origins reachable from `cid` contain no cycles
/// (defending `compile_query` against malformed hand-crafted cyclic RQ).
fn Planner::validate_setop_origin_acyclic(
  self : Planner,
  cid : Int32,
  span : @syntax.Span,
) -> Result[Unit, SqlError] {
  self.validate_setop_origin_acyclic_inner(cid, Map([]), Map([]), span)
}

///|
fn Planner::validate_setop_origin_acyclic_inner(
  self : Planner,
  cid : Int32,
  visiting : Map[Int32, Bool],
  done : Map[Int32, Bool],
  span : @syntax.Span,
) -> Result[Unit, SqlError] {
  if done.contains(cid) {
    return Ok(())
  }
  if visiting.contains(cid) {
    return Err(
      SqlError::new(
        InvalidIr,
        "cyclic `SetOp`/`LoopCol` column origin detected at column id \{cid}",
        span,
      ),
    )
  }
  match self.query.column_meta(cid) {
    Some(meta) =>
      match meta.origin {
        SetOp(_, l_cid, r_cid) | LoopCol(l_cid, r_cid) => {
          visiting.set(cid, true)
          match
            self.validate_setop_origin_acyclic_inner(
              l_cid, visiting, done, span,
            ) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
          match
            self.validate_setop_origin_acyclic_inner(
              r_cid, visiting, done, span,
            ) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
          visiting.remove(cid)
          done.set(cid, true)
          Ok(())
        }
        _ => {
          done.set(cid, true)
          Ok(())
        }
      }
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

///|
/// Build a `SELECT v1 AS c1, ... UNION ALL SELECT ...` body from `RelationKind::Literal`,
/// returning both the `SqlBody` and the case-insensitively deduplicated physical column names
/// used when `in_cte == true`.
fn Planner::build_literal_union_all_with_names(
  self : Planner,
  col_names : Array[String],
  rows : Array[Array[@rq.Expr]],
  in_cte : Bool,
  span : @syntax.Span,
) -> Result[(SqlBody, Array[String]), SqlError] {
  if col_names.is_empty() {
    return Err(
      SqlError::new(
        InvalidIr,
        "inline table literal must have at least one column",
        span,
      ),
    )
  }
  let phys_names : Array[String] = []
  let quoted_cols : Array[String] = []
  let wrap_col_plus : Array[Bool] = []
  let check_mixed = self.dialect == Sqlite && in_cte && rows.length() > 1
  let reserved = if in_cte {
    self.collect_reserved_internal_names()
  } else {
    Map([])
  }
  let used_names : Map[String, Bool] = Map([])
  for col_idx in 0..<col_names.length() {
    let cname = col_names[col_idx]
    let phys_name = if in_cte {
      if !cname.is_empty() && !used_names.contains(ascii_to_lower(cname)) {
        used_names.set(ascii_to_lower(cname), true)
        cname
      } else {
        self.alloc_internal_col_name(used_names, reserved)
      }
    } else {
      cname
    }
    phys_names.push(phys_name)
    match self.quote_ident(phys_name, span) {
      Ok(q) => quoted_cols.push(q)
      Err(e) => return Err(e)
    }
    if check_mixed {
      let (_, _, _, is_mixed) = literal_col_info(rows, col_idx)
      wrap_col_plus.push(is_mixed)
    } else {
      wrap_col_plus.push(false)
    }
  }
  if rows.is_empty() {
    let items : Array[SqlSelectItem] = []
    for col_idx in 0..<quoted_cols.length() {
      match
        self.budget.charge_bytes(utf8_byte_len(quoted_cols[col_idx]) + 10, span) {
        Ok(_) => ()
        Err(e) => return Err(e)
      }
      items.push(Expr("NULL", Some(quoted_cols[col_idx])))
    }
    let (from_sql, wheres_sql, pagination) : (
      String?,
      Array[String],
      SqlPagination,
    ) = match self.dialect {
      Mysql => (Some("DUAL"), ["FALSE"], NoPagination)
      Oracle => (Some("DUAL"), ["1 = 0"], NoPagination)
      Mssql => (None, ["1 = 0"], NoPagination)
      Bigquery => (None, [], Trailing("LIMIT 0"))
      Sqlite
      | Postgres
      | Duckdb
      | Clickhouse
      | Generic
      | Ansi
      | Snowflake
      | Redshift
      | Glaredb => (None, ["FALSE"], NoPagination)
    }
    return Ok(
      (
        Select({
          distinct_on: [],
          items,
          from: from_sql,
          joins: [],
          wheres: wheres_sql,
          group_by: [],
          havings: [],
          qualifies: [],
          order_by: [],
          pagination,
        }),
        phys_names,
      ),
    )
  }
  let empty_ctx : ExprRenderCtx = {
    query: self.query,
    dialect: self.dialect,
    policy: self.policy,
    bindings: Map([]),
    qualify_source_cols: false,
    allow_aggregates: false,
    allow_windows: false,
    order_by_aliases: None,
    order_by_has_wildcard: false,
    expanding_cids: [],
    known_float_cids: self.known_float_cids,
    sstring_source_cids: self.sstring_source_cids,
    non_numeric_cids: self.non_numeric_cids,
    case_depth: 0,
    context: Scalar,
    validate_only: false,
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
      let expr_sql = if wrap_col_plus[col_idx] {
        match self.budget.charge_bytes(3, span) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
        "+(" + rendered.sql + ")"
      } else {
        rendered.sql
      }
      let alias_opt : String? = if row_idx == 0 {
        Some(quoted_cols[col_idx])
      } else {
        None
      }
      items.push(Expr(expr_sql, alias_opt))
    }
    selects.push({
      distinct_on: [],
      items,
      from: if self.dialect == Oracle {
        Some("DUAL")
      } else {
        None
      },
      joins: [],
      wheres: [],
      group_by: [],
      havings: [],
      qualifies: [],
      order_by: [],
      pagination: NoPagination,
    })
  }
  let body : SqlBody = if selects.length() == 1 {
    Select(selects[0])
  } else {
    UnionAll(selects)
  }
  Ok((body, phys_names))
}

///|
/// Build a `SELECT v1 AS c1, ... UNION ALL SELECT ...` body from `RelationKind::Literal`.
fn Planner::build_literal_union_all(
  self : Planner,
  col_names : Array[String],
  rows : Array[Array[@rq.Expr]],
  in_cte : Bool,
  span : @syntax.Span,
) -> Result[SqlBody, SqlError] {
  match self.build_literal_union_all_with_names(col_names, rows, in_cte, span) {
    Ok((body, _)) => Ok(body)
    Err(e) => Err(e)
  }
}

///|
/// Render a structured `std.read_csv` / `std.read_parquet` / `std.read_json` relation
/// encoded inside `RelationKind::SString([Expr(BuiltinCall(...), None)])`.
/// Re-validates all arguments (including for hand-constructed RQ IR) and escapes paths
/// strictly via target-dialect string quoting.
fn Planner::build_read_file_body(
  self : Planner,
  name : String,
  args : Array[@rq.Expr],
  span : @syntax.Span,
) -> Result[SqlBody, SqlError] {
  let validate_path = fn(arg : @rq.Expr) -> Result[String, SqlError] {
    match arg.kind {
      Literal(String(path)) | Literal(RawString(path)) => {
        if path.is_empty() {
          return Err(
            SqlError::new(InvalidIr, "`\{name}` path cannot be empty", arg.span),
          )
        }
        if contains_nul(path) {
          return Err(
            SqlError::new(
              UnsupportedExpression,
              "`\{name}` path cannot contain NUL byte (\\u0000)",
              arg.span,
            ),
          )
        }
        Ok(path)
      }
      _ =>
        Err(
          SqlError::new(
            InvalidIr,
            "`\{name}` expects a static string literal path",
            arg.span,
          ),
        )
    }
  }
  let (
    path,
    binary_as_string,
    file_row_number,
    hive_partitioning,
    union_by_name,
    has_explicit_opts,
  ) : (String, Bool, Bool, Bool?, Bool, Bool) = if name == "std.read_parquet" {
    match args {
      [path_arg] => {
        let p = match validate_path(path_arg) {
          Ok(v) => v
          Err(e) => return Err(e)
        }
        (p, false, false, None, false, false)
      }
      [path_arg, b_arg, f_arg, h_arg, u_arg] => {
        let p = match validate_path(path_arg) {
          Ok(v) => v
          Err(e) => return Err(e)
        }
        let b = match b_arg.kind {
          Literal(Bool(v)) => v
          _ =>
            return Err(
              SqlError::new(
                InvalidIr,
                "`std.read_parquet` `binary_as_string` must be a boolean literal",
                b_arg.span,
              ),
            )
        }
        let f = match f_arg.kind {
          Literal(Bool(v)) => v
          _ =>
            return Err(
              SqlError::new(
                InvalidIr,
                "`std.read_parquet` `file_row_number` must be a boolean literal",
                f_arg.span,
              ),
            )
        }
        let h : Bool? = match h_arg.kind {
          Literal(Bool(v)) => Some(v)
          Literal(Null) => None
          _ =>
            return Err(
              SqlError::new(
                InvalidIr,
                "`std.read_parquet` `hive_partitioning` must be a boolean or null literal",
                h_arg.span,
              ),
            )
        }
        let u = match u_arg.kind {
          Literal(Bool(v)) => v
          _ =>
            return Err(
              SqlError::new(
                InvalidIr,
                "`std.read_parquet` `union_by_name` must be a boolean literal",
                u_arg.span,
              ),
            )
        }
        let explicit = b || f || h is Some(_) || u
        (p, b, f, h, u, explicit)
      }
      [path_arg, b_arg, f_arg, h_arg, u_arg, exp_arg] => {
        let p = match validate_path(path_arg) {
          Ok(v) => v
          Err(e) => return Err(e)
        }
        let b = match b_arg.kind {
          Literal(Bool(v)) => v
          _ =>
            return Err(
              SqlError::new(
                InvalidIr,
                "`std.read_parquet` `binary_as_string` must be a boolean literal",
                b_arg.span,
              ),
            )
        }
        let f = match f_arg.kind {
          Literal(Bool(v)) => v
          _ =>
            return Err(
              SqlError::new(
                InvalidIr,
                "`std.read_parquet` `file_row_number` must be a boolean literal",
                f_arg.span,
              ),
            )
        }
        let h : Bool? = match h_arg.kind {
          Literal(Bool(v)) => Some(v)
          Literal(Null) => None
          _ =>
            return Err(
              SqlError::new(
                InvalidIr,
                "`std.read_parquet` `hive_partitioning` must be a boolean or null literal",
                h_arg.span,
              ),
            )
        }
        let u = match u_arg.kind {
          Literal(Bool(v)) => v
          _ =>
            return Err(
              SqlError::new(
                InvalidIr,
                "`std.read_parquet` `union_by_name` must be a boolean literal",
                u_arg.span,
              ),
            )
        }
        let explicit = match exp_arg.kind {
          Literal(Bool(v)) => v
          _ =>
            return Err(
              SqlError::new(
                InvalidIr,
                "`std.read_parquet` options flag must be a boolean literal",
                exp_arg.span,
              ),
            )
        }
        let has_non_default = b || f || h is Some(_) || u
        if !explicit && has_non_default {
          return Err(
            SqlError::new(
              InvalidIr,
              "`std.read_parquet` options flag is false while non-default parquet options are set",
              exp_arg.span,
            ),
          )
        }
        (p, b, f, h, u, explicit)
      }
      _ =>
        return Err(
          SqlError::new(
            InvalidIr,
            "`std.read_parquet` expects 1, 5, or 6 structured arguments, got \{args.length()}",
            span,
          ),
        )
    }
  } else {
    match args {
      [path_arg] => {
        let p = match validate_path(path_arg) {
          Ok(v) => v
          Err(e) => return Err(e)
        }
        (p, false, false, None, false, false)
      }
      _ =>
        return Err(
          SqlError::new(
            InvalidIr,
            "`\{name}` expects 1 structured path argument, got \{args.length()}",
            span,
          ),
        )
    }
  }
  let (q_path, _) = match quote_string_literal(path, self.dialect, span) {
    Ok(pair) => pair
    Err(e) => return Err(e)
  }
  let table_expr_sql : String = match (name, self.dialect) {
    ("std.read_csv", Duckdb) => "read_csv_auto(" + q_path + ")"
    ("std.read_json", Duckdb) => "read_json_auto(" + q_path + ")"
    ("std.read_parquet", Duckdb) => {
      let b_str = if binary_as_string { "true" } else { "false" }
      let f_str = if file_row_number { "true" } else { "false" }
      let h_str = match hive_partitioning {
        Some(true) => "true"
        Some(false) => "false"
        None => "NULL"
      }
      let u_str = if union_by_name { "true" } else { "false" }
      "read_parquet(" +
      q_path +
      ", binary_as_string = " +
      b_str +
      ", file_row_number = " +
      f_str +
      ", hive_partitioning = " +
      h_str +
      ", union_by_name = " +
      u_str +
      ")"
    }
    ("std.read_csv", Clickhouse) => "file(" + q_path + ", 'CSV')"
    ("std.read_parquet", Clickhouse) =>
      if has_explicit_opts {
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "`std.read_parquet` DuckDB-specific named options are not supported in `sql.clickhouse`",
            span,
            hint="omit DuckDB parquet options or target `sql.duckdb`",
          ),
        )
      } else {
        "file(" + q_path + ", 'Parquet')"
      }
    ("std.read_json", Clickhouse) => "file(" + q_path + ", 'JSONEachRow')"
    ("std.read_csv", Glaredb) => "csv_scan(" + q_path + ")"
    ("std.read_parquet", Glaredb) =>
      if has_explicit_opts {
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "`std.read_parquet` DuckDB-specific named options are not supported in `sql.glaredb`",
            span,
            hint="omit DuckDB parquet options or target `sql.duckdb`",
          ),
        )
      } else {
        "parquet_scan(" + q_path + ")"
      }
    ("std.read_csv", Generic) => "read_csv(" + q_path + ")"
    ("std.read_parquet", Generic) =>
      if has_explicit_opts {
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "`std.read_parquet` named options are only supported in `sql.duckdb`",
            span,
            hint="omit parquet options or target `sql.duckdb`",
          ),
        )
      } else {
        "read_parquet(" + q_path + ")"
      }
    ("std.read_json", Generic) => "read_json(" + q_path + ")"
    _ =>
      return Err(
        SqlError::new(
          UnsupportedFeature,
          "`\{name}` is not supported in `\{self.dialect.as_str()}` (target engine has no built-in file table function)",
          span,
          hint="use `sql.duckdb`, `sql.clickhouse`, `sql.glaredb`, or `sql.generic`",
        ),
      )
  }
  let full_sql = "SELECT * FROM " + table_expr_sql
  match self.budget.charge_bytes(utf8_byte_len(full_sql), span) {
    Ok(_) => Ok(RawSql(full_sql))
    Err(e) => Err(e)
  }
}

///|
/// Render a `RelationKind::SString` into `SqlBody::RawSql`.
fn Planner::build_sstring_body(
  self : Planner,
  parts : Array[@rq.InterpolatePart],
  span : @syntax.Span,
) -> Result[SqlBody, SqlError] {
  match parts {
    [
      Expr(
        {
          kind: BuiltinCall(
            "std.read_csv"
            | "std.read_parquet"
            | "std.read_json" as rf_name,
            rf_args,
          ),
          span: rf_span,
        },
        None,
      ),
    ] => return self.build_read_file_body(rf_name, rf_args, rf_span)
    _ => ()
  }
  let empty_ctx : ExprRenderCtx = {
    query: self.query,
    dialect: self.dialect,
    policy: self.policy,
    bindings: Map([]),
    qualify_source_cols: false,
    allow_aggregates: false,
    allow_windows: false,
    order_by_aliases: None,
    order_by_has_wildcard: false,
    expanding_cids: [],
    known_float_cids: self.known_float_cids,
    sstring_source_cids: self.sstring_source_cids,
    non_numeric_cids: self.non_numeric_cids,
    case_depth: 0,
    context: Scalar,
    validate_only: false,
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
      SetOp(_, bottom_tref, mapping, sspan) => {
        match self.require_table_decl(bottom_tref.source, sspan) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
        if mapping.is_empty() {
          return Err(
            SqlError::new(
              InvalidIr,
              "`SetOp` transform cannot have an empty column mapping",
              sspan,
            ),
          )
        }
        for triple in mapping {
          let (out_cid, l_cid, r_cid) = triple
          match self.validate_setop_origin_acyclic(out_cid, sspan) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
          match self.validate_setop_origin_acyclic(l_cid, sspan) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
          match self.validate_setop_origin_acyclic(r_cid, sspan) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
        }
      }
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
      SetOp(_, _, mapping, _) => {
        for triple in mapping {
          let (_, l_cid, _) = triple
          if wc_cids.contains(l_cid) {
            return true
          }
          match self.query.column_meta(l_cid) {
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
      SetOp(_, bottom_tref, mapping, _) => {
        right_tref_ids.set(bottom_tref.id, true)
        for pair in bottom_tref.columns {
          let (_, cid) = pair
          defined_after.set(cid, true)
        }
        for triple in mapping {
          let (out_cid, _, _) = triple
          defined_after.set(out_cid, true)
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
    // Propagate `defined_after` across `SetOp`-origin wildcard-materialized columns
    // (fixed-point bounded by column count so hand-crafted out-of-order RQ is covered too).
    let mut changed = true
    while changed {
      changed = false
      for meta in self.query.columns {
        if !defined_after.contains(meta.id) {
          match meta.origin {
            SetOp(_, l_cid, r_cid) | LoopCol(l_cid, r_cid) if defined_after.contains(
                l_cid,
              ) ||
              defined_after.contains(r_cid) => {
              defined_after.set(meta.id, true)
              changed = true
            }
            _ => ()
          }
        }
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
  // Prefer final/next Select order first for cleaner CTE projection lists, stopping at `SetOp`.
  for i in from_idx..<transforms.length() {
    match transforms[i] {
      Select(cids) => {
        for cid in cids {
          add_if_live(cid)
        }
        break
      }
      SetOp(_, _, mapping, _) => {
        for triple in mapping {
          let (_, l_cid, _) = triple
          add_if_live(l_cid)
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
        collect_compute_cids(comp, refs, Map([]))
        for cid in refs {
          add_if_live(cid)
        }
        match self.rank_exec_deps.get(comp.id) {
          Some(win_deps) =>
            for dep_cid in win_deps {
              add_if_live(dep_cid)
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
      SetOp(_, _, mapping, _) =>
        for triple in mapping {
          let (_, l_cid, _) = triple
          add_if_live(l_cid)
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
fn rank_validation_arg(comp : @rq.Compute) -> (String, @rq.Expr)? {
  match (comp.window, comp.expr.kind) {
    (
      Some(_),
      BuiltinCall(
        "std.rank"
        | "std.rank_dense"
        | "std.row_number" as name,
        [arg],
      ),
    ) => Some((name, arg))
    _ => None
  }
}

///|
fn collect_compute_cids(
  comp : @rq.Compute,
  refs : Array[Int32],
  seen : Map[Int32, Bool],
) -> Unit {
  if rank_validation_arg(comp) is None {
    collect_expr_cids(comp.expr, refs, seen)
  }
  if comp.window is Some(win) {
    for cid in win.partition {
      if !seen.contains(cid) {
        seen.set(cid, true)
        refs.push(cid)
      }
    }
    for sort in win.sort {
      if !seen.contains(sort.column) {
        seen.set(sort.column, true)
        refs.push(sort.column)
      }
    }
    if win.frame is Some(frame) {
      if frame.start is Some(start) {
        collect_expr_cids(start, refs, seen)
      }
      if frame.end is Some(end) {
        collect_expr_cids(end, refs, seen)
      }
    }
  }
}

///|
fn collect_compute_dependencies(
  refs : Array[Int32],
  computes : Map[Int32, @rq.Compute],
) -> Map[Int32, Bool] {
  let found : Map[Int32, Bool] = Map([])
  let mut i = 0
  while i < refs.length() {
    let cid = refs[i]
    i += 1
    if !found.contains(cid) && computes.get(cid) is Some(comp) {
      found.set(cid, true)
      collect_compute_cids(comp, refs, Map([]))
    }
  }
  found
}

///|
/// Bind logical columns before CTE projection. A previously defined column is
/// a value in this scope, even if its computation is never evaluated by SQL.
fn Planner::rank_validation_ctx(
  self : Planner,
  stage : StageState,
  visible : Map[Int32, Bool],
  refs : Array[Int32],
) -> ExprRenderCtx {
  let bindings : Map[Int32, ColBinding] = Map([])
  for cid in refs {
    if visible.get(cid) is Some(true) {
      continue
    }
    let mut in_scope = visible.get(cid) is Some(false)
    if !in_scope {
      for wc, is_wildcard in visible {
        if is_wildcard && self.cid_matches_setop_wildcard(stage, cid, wc) {
          in_scope = true
          break
        }
      }
    }
    if in_scope && self.query.column_meta(cid) is Some(meta) {
      bindings.set(cid, Source(meta.name.unwrap_or("_v"), ""))
    }
  }
  {
    query: self.query,
    dialect: self.dialect,
    policy: self.policy,
    bindings,
    qualify_source_cols: false,
    allow_aggregates: false,
    allow_windows: false,
    order_by_aliases: None,
    order_by_has_wildcard: false,
    expanding_cids: [],
    known_float_cids: self.known_float_cids,
    sstring_source_cids: self.sstring_source_cids,
    non_numeric_cids: self.non_numeric_cids,
    case_depth: 0,
    context: Scalar,
    validate_only: true,
    budget: self.budget,
  }
}

///|
/// Validate rank operands in the logical pipeline, then release their column
/// references before planning runtime CTEs.
/// - For live `std.rank` / `std.rank_dense` outputs (reachable from `Select`,
///   `Filter`, `Sort`, `Take`, `Aggregate`, `Join`, or `SetOp`), retain any window
///   `Compute`s reachable from their operand in `self.rank_exec_deps` so those
///   windows execute in a preceding CTE stage (matching `prqlc 0.13.14` and
///   preserving inner runtime errors such as `ABS(INT64_MIN)` overflow).
/// - For dropped `rank`/`rank_dense` outputs, plain scalar operands, and all
///   `std.row_number` operands, prune dead operand computes while still running
///   full static validation (`validate_only`) so invalid expressions are never hidden.
fn Planner::prepare_rank_pipeline(
  self : Planner,
  transforms : Array[@rq.Transform],
  stage : StageState,
) -> Result[Array[@rq.Transform], SqlError] {
  let rank_refs : Array[Int32] = []
  let ref_seen : Map[Int32, Bool] = Map([])
  let mut has_rank_arg = false
  for transform in transforms {
    if transform is Compute(comp) && rank_validation_arg(comp) is Some((_, arg)) {
      has_rank_arg = true
      collect_expr_cids(arg, rank_refs, ref_seen)
    }
  }
  if !has_rank_arg {
    return Ok(transforms)
  }
  let computes : Map[Int32, @rq.Compute] = Map([])
  for transform in transforms {
    if transform is Compute(comp) {
      computes.set(comp.id, comp)
    }
  }
  // Map each `std.rank` / `std.rank_dense` compute to window computes reachable from its operand.
  let rank_win_deps_local : Map[Int32, Array[Int32]] = Map([])
  for transform in transforms {
    if transform is Compute(comp) &&
      rank_validation_arg(comp) is Some((name, arg)) &&
      (name == "std.rank" || name == "std.rank_dense") {
      let arg_refs : Array[Int32] = []
      collect_expr_cids(arg, arg_refs, Map([]))
      let arg_deps = collect_compute_dependencies(arg_refs, computes)
      let win_deps : Array[Int32] = []
      for dep_cid, _ in arg_deps {
        if dep_cid != comp.id &&
          computes.get(dep_cid) is Some(dep_comp) &&
          dep_comp.window is Some(_) {
          win_deps.push(dep_cid)
        }
      }
      if !win_deps.is_empty() {
        rank_win_deps_local.set(comp.id, win_deps)
      }
    }
  }
  let candidates = collect_compute_dependencies(rank_refs, computes)
  // Backward runtime reachability from all non-Compute consumers (`Select`, `Filter`,
  // `Sort`, `Take`, `Aggregate`, `Join`, `SetOp`) over ALL computes + `rank_win_deps_local`.
  let non_compute_roots : Array[@rq.Transform] = []
  for transform in transforms {
    match transform {
      Compute(_) => ()
      _ => non_compute_roots.push(transform)
    }
  }
  let root_refs = self.collect_live_cids(non_compute_roots, 0, [])
  let live_all : Map[Int32, Bool] = Map([])
  let queue : Array[Int32] = root_refs.copy()
  let mut qi = 0
  while qi < queue.length() {
    let cid = queue[qi]
    qi += 1
    if !live_all.contains(cid) && computes.get(cid) is Some(comp) {
      live_all.set(cid, true)
      collect_compute_cids(comp, queue, Map([]))
      match rank_win_deps_local.get(cid) {
        Some(win_deps) =>
          for wcid in win_deps {
            queue.push(wcid)
          }
        None => ()
      }
    }
  }
  // Persist `rank_exec_deps` ONLY for live `rank`/`rank_dense` computes so dropped
  // rank outputs never force CTE materialization downstream.
  for rank_cid, win_deps in rank_win_deps_local {
    if live_all.contains(rank_cid) {
      self.rank_exec_deps.set(rank_cid, win_deps)
    }
  }
  let live = live_all
  let mut visible : Map[Int32, Bool] = Map([])
  let runtime : Array[@rq.Transform] = []
  for transform in transforms {
    match transform {
      From(tref) | Join(_, tref, _, _) =>
        for (kind, cid) in tref.columns {
          visible.set(cid, kind == Wildcard)
        }
      Select(cids) => {
        visible = Map([])
        for cid in cids {
          visible.set(cid, self.is_wildcard_cid(cid))
        }
      }
      Aggregate(keys, cids) => {
        visible = Map([])
        for cid in keys {
          visible.set(cid, false)
        }
        for cid in cids {
          visible.set(cid, false)
        }
      }
      SetOp(_, _, mapping, _) => {
        visible = Map([])
        for (cid, _, _) in mapping {
          visible.set(cid, self.is_wildcard_cid(cid))
        }
      }
      Compute(comp) => {
        let mut planned = comp
        if rank_validation_arg(comp) is Some((name, arg)) {
          let refs = []
          collect_expr_cids(arg, refs, Map([]))
          let ctx = self.rank_validation_ctx(stage, visible, refs)
          match validate_discarded_expr(arg, ctx) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
          planned = {
            ..comp,
            expr: { ..comp.expr, kind: BuiltinCall(name, []), },
          }
        }
        let is_candidate = candidates.contains(comp.id)
        // Keep aggregate computes for `Transform::Aggregate`'s list of IDs.
        // Its later projection can still omit an aggregate value that is unused.
        let keep = !is_candidate ||
          comp.is_aggregation ||
          live.contains(comp.id)
        if !keep || (is_candidate && comp.is_aggregation) {
          let refs = []
          collect_compute_cids(planned, refs, Map([]))
          let ctx = self.rank_validation_ctx(stage, visible, refs)
          let checked = if planned.window is Some(_) {
            render_window_compute(planned, { ..ctx, allow_windows: true, })
          } else {
            render_expr(planned.expr, {
              ..ctx,
              allow_aggregates: comp.is_aggregation,
            })
          }
          match checked {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
        }
        visible.set(comp.id, false)
        if keep {
          runtime.push(Compute(planned))
        }
        continue
      }
      _ => ()
    }
    runtime.push(transform)
  }
  Ok(runtime)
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
    SetOp(kind, bottom_tref, mapping, sspan) => {
      let next_map : Array[(Int32, Int32, Int32)] = []
      for triple in mapping {
        let (out_cid, l_cid, r_cid) = triple
        let next_l = match remap.get(l_cid) {
          Some(m) => m
          None => l_cid
        }
        next_map.push((out_cid, next_l, r_cid))
      }
      SetOp(kind, bottom_tref, next_map, sspan)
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
  // Check whether any `TableDecl` in this pipeline contains a window `Compute`.
  if self.table_decl_has_window(decl) {
    return true
  }
  // Verify that EVERY downstream `Select` retaining `tref`'s wildcard `cid` (and the final `Select`)
  // preserves `decl.relation.columns` (`Wildcard` + all extra `Single`s) in exact contiguous order
  // with count 1; otherwise materializing `decl` as a CTE would leak dropped columns (`select !{r}`)
  // or silently reorder columns relative to `*`.
  let mut wc_offset : Int32 = -1
  let mut wc_count : Int32 = 0
  let decl_cids : Array[Int32] = []
  if tref.columns.length() < decl_col_count {
    return true
  }
  for j in 0..<decl_col_count {
    let (rel_col, cid) = tref.columns[j]
    decl_cids.push(cid)
    match rel_col {
      Wildcard => {
        wc_offset = j
        wc_count += 1
      }
      Single(_) => ()
    }
  }
  if wc_count != 1 || wc_offset < 0 {
    return true
  }
  let tref_wc_cid = decl_cids[wc_offset]
  let last_tr_idx = transforms.length() - 1
  for ti in 1..<transforms.length() {
    match transforms[ti] {
      Select(scids) => {
        let scid_pos : Map[Int32, Int32] = Map([])
        let scid_count : Map[Int32, Int32] = Map([])
        for idx in 0..<scids.length() {
          let scid = scids[idx]
          if !scid_pos.contains(scid) {
            scid_pos.set(scid, idx)
          }
          let prev = scid_count.get(scid).unwrap_or(0)
          scid_count.set(scid, prev + 1)
        }
        let has_tref_wc = scid_count.contains(tref_wc_cid)
        if ti == last_tr_idx || has_tref_wc {
          match (scid_pos.get(tref_wc_cid), scid_count.get(tref_wc_cid)) {
            (Some(wc_pos), Some(1)) => {
              let base = wc_pos - wc_offset
              if base < 0 || base + decl_col_count > scids.length() {
                return true
              }
              for j in 0..<decl_col_count {
                let expected_cid = decl_cids[j]
                if scids[base + j] != expected_cid ||
                  scid_count.get(expected_cid) != Some(1) {
                  return true
                }
              }
            }
            _ => return true
          }
        }
      }
      _ => ()
    }
  }
  // Check whether any column referenced inside `decl` itself (`Compute`, `Filter`, `Sort`, `Take.sort`)
  // has a `TableColumn`, `LoopCol`, or `SetOp` column with the same name as an extra `Single` column (shadowing).
  let cid_shadows_extra = fn(rcid : Int32) -> Bool {
    match self.query.column_meta(rcid) {
      Some(meta) =>
        match meta.origin {
          TableColumn(_, _, cname) =>
            extra_single_names.contains(ascii_to_lower(cname))
          LoopCol(_, _) | SetOp(_, _, _) =>
            match meta.name {
              Some(cname) if !cname.is_empty() =>
                extra_single_names.contains(ascii_to_lower(cname))
              _ => false
            }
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
            collect_compute_cids(comp, refs, Map([]))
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
        collect_compute_cids(comp, refs, Map([]))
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
      SetOp(_, _, mapping, _) =>
        for triple in mapping {
          let (_, l_cid, _) = triple
          if extra_single_cids.contains(l_cid) {
            return true
          }
        }
      _ => ()
    }
  }
  false
}

///|
/// Recursively check (with cycle detection) whether a `Pipeline` `TableDecl` (or any
/// upstream `From` / `Join` `TableDecl` feeding it) contains a window `Compute` or
/// partitioned `Take`.
fn Planner::table_decl_has_window(self : Planner, decl : @rq.TableDecl) -> Bool {
  self.table_decl_has_window_inner(decl, [])
}

///|
fn Planner::table_decl_has_window_inner(
  self : Planner,
  decl : @rq.TableDecl,
  visited : Array[Int32],
) -> Bool {
  if visited.contains(decl.id) {
    return false
  }
  match decl.relation.kind {
    Pipeline(trs) => {
      let next_visited = visited.copy()
      next_visited.push(decl.id)
      for i in 0..<trs.length() {
        match trs[i] {
          From(inner_tref) =>
            match self.query.table_decl(inner_tref.source) {
              Some(upstream) =>
                if self.table_decl_has_window_inner(upstream, next_visited) {
                  return true
                }
              None => ()
            }
          Join(_, right_tref, _, _) =>
            match self.query.table_decl(right_tref.source) {
              Some(rhs_decl) =>
                if self.table_decl_has_window_inner(rhs_decl, next_visited) {
                  return true
                }
              None => ()
            }
          SetOp(_, bottom_tref, _, _) =>
            match self.query.table_decl(bottom_tref.source) {
              Some(rhs_decl) =>
                if self.table_decl_has_window_inner(rhs_decl, next_visited) {
                  return true
                }
              None => ()
            }
          Compute(comp) if comp.window is Some(_) => return true
          Take(take) if !take.partition.is_empty() => return true
          _ => ()
        }
      }
      false
    }
    _ => false
  }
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
          Sort(sorts) => {
            has_active_sort = !sorts.is_empty()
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
              match eval_take_clause(take, self.dialect, decl.relation.span) {
                Ok(NoOp) => ()
                _ => stage_has_take = true
              }
            }
          Aggregate(_, _) => {
            has_active_sort = false
            stage_has_take = false
            saw_aggregate = true
          }
          SetOp(_, _, _, _) => {
            // `SetOp` clears sort order in PRQL and isolates any upstream `From` sort.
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
/// Build a canonical lowercased table path key for external-table affinity provenance.
fn extern_table_path_key(parts : Array[String]) -> String {
  let sb = StringBuilder()
  for i in 0..<parts.length() {
    if i > 0 {
      sb.write_char('.')
    }
    sb.write_string(ascii_to_lower(parts[i]))
  }
  sb.to_string()
}

///|
/// Map a SQLite `CAST(... AS <ty>)` type name to SQLite's exact 5-rule type affinity.
fn sqlite_cast_affinity(raw_ty : String, span : @syntax.Span) -> String {
  match map_cast_type(raw_ty, Sqlite, span) {
    Ok(sql_ty) => {
      let upper = sql_ty.to_upper()
      if upper.contains("INT") {
        "INTEGER"
      } else if upper.contains("CHAR") ||
        upper.contains("CLOB") ||
        upper.contains("TEXT") {
        "TEXT"
      } else if upper.contains("BLOB") || upper.is_empty() {
        "NONE"
      } else if upper.contains("REAL") ||
        upper.contains("FLOA") ||
        upper.contains("DOUB") {
        "REAL"
      } else {
        "NUMERIC"
      }
    }
    Err(_) => "NONE"
  }
}

///|
/// Check whether an expression contains a raw `SString` without needing a `StageState`.
fn expr_contains_sstring_plain(expr : @rq.Expr) -> Bool {
  match expr.kind {
    SString(_) => true
    Unary(_, inner) | Cast(inner, _) => expr_contains_sstring_plain(inner)
    Binary(_, l, r) =>
      expr_contains_sstring_plain(l) || expr_contains_sstring_plain(r)
    BuiltinCall(_, args) | Array(args) => {
      for a in args {
        if expr_contains_sstring_plain(a) {
          return true
        }
      }
      false
    }
    Case(branches, otherwise) => {
      for br in branches {
        let (c, v) = br
        if expr_contains_sstring_plain(c) || expr_contains_sstring_plain(v) {
          return true
        }
      }
      match otherwise {
        Some(o) => expr_contains_sstring_plain(o)
        None => false
      }
    }
    FString(parts) => {
      for p in parts {
        match p {
          Expr(e, _) => if expr_contains_sstring_plain(e) { return true }
          Literal(_) => ()
        }
      }
      false
    }
    Range(s, e) => {
      let s_has = match s {
        Some(se) => expr_contains_sstring_plain(se)
        None => false
      }
      let e_has = match e {
        Some(ee) => expr_contains_sstring_plain(ee)
        None => false
      }
      s_has || e_has
    }
    ColumnRef(_) | Literal(_) | Param(_) => false
  }
}

///|
/// Determine `(affinity_prov, collation_prov, has_sstring, is_mixed_affinity)` for column
/// `col_idx` of a `RelationKind::Literal`.
/// `is_mixed_affinity` is `true` when `rows.length() > 1` and the rows do not all share
/// a provably identical SQLite affinity (e.g. a plain `INTEGER` literal mixed with
/// `CAST(... AS REAL)` or an opaque `SString`), requiring `+(expr)` on every row when
/// materialized as a SQLite CTE.
fn literal_col_info(
  rows : Array[Array[@rq.Expr]],
  col_idx : Int32,
) -> (SqliteAffinityProv, SqliteCollationProv, Bool, Bool) {
  let mut has_sstring = false
  let mut first_aff : SqliteAffinityProv? = None
  let mut is_mixed = false
  for row in rows {
    if col_idx < row.length() {
      let e = row[col_idx]
      if expr_contains_sstring_plain(e) {
        has_sstring = true
      }
      let row_aff : SqliteAffinityProv = match e.kind {
        Cast(_, ty) => {
          let aff = sqlite_cast_affinity(ty, e.span)
          if aff == "NONE" {
            KnownNone
          } else {
            KnownCast(aff)
          }
        }
        Binary(DivInt, _, _) => KnownCast("INTEGER")
        SString(_) => Unknown
        _ => KnownNone
      }
      match first_aff {
        None => first_aff = Some(row_aff)
        Some(prev) =>
          if !sqlite_affinities_provably_same(prev, row_aff) {
            is_mixed = true
          }
      }
    }
  }
  let coll : SqliteCollationProv = if has_sstring {
    OpaqueSString
  } else {
    NoCollation
  }
  if rows.length() <= 1 {
    let aff : SqliteAffinityProv = match first_aff {
      Some(a) => a
      None => KnownNone
    }
    (aff, coll, has_sstring, false)
  } else if is_mixed {
    (Unknown, coll, has_sstring, true)
  } else {
    let aff : SqliteAffinityProv = match first_aff {
      Some(a) => a
      None => KnownNone
    }
    (aff, coll, has_sstring, false)
  }
}

///|
/// Check whether a `Pipeline` `TableDecl` exposes an open wildcard AND contains (or wraps via
/// `From`) an open-wildcard `SetOp` (cycle-safe).
fn Planner::table_decl_is_open_setop(
  self : Planner,
  decl : @rq.TableDecl,
) -> Bool {
  self.table_decl_is_open_setop_inner(decl, [])
}

///|
fn Planner::table_decl_is_open_setop_inner(
  self : Planner,
  decl : @rq.TableDecl,
  visited : Array[Int32],
) -> Bool {
  if visited.contains(decl.id) {
    return false
  }
  let mut has_wc = false
  for col in decl.relation.columns {
    match col {
      Wildcard => {
        has_wc = true
        break
      }
      Single(_) => ()
    }
  }
  if !has_wc {
    return false
  }
  match decl.relation.kind {
    Pipeline(trs) => {
      for tr in trs {
        match tr {
          SetOp(_, _, _, _) => return true
          _ => ()
        }
      }
      if !trs.is_empty() {
        match trs[0] {
          From(inner_tref) =>
            match self.query.table_decl(inner_tref.source) {
              Some(upstream) => {
                let next_visited = visited.copy()
                next_visited.push(decl.id)
                return self.table_decl_is_open_setop_inner(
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
/// Materialize a `TableDecl` as a CTE (cached by `decl.id` and closed/open/drop-sort mode) and return its metadata.
fn Planner::materialize_table_decl(
  self : Planner,
  decl : @rq.TableDecl,
  force_alias_extra_singles : Bool,
  span : @syntax.Span,
  allow_drop_trailing_sort~ : Bool = false,
) -> Result[MaterializedTable, SqlError] {
  let cache = if force_alias_extra_singles {
    self.materialized_closed
  } else if allow_drop_trailing_sort &&
    self.table_decl_has_trailing_untaken_sort(decl) {
    self.materialized_drop_sort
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
    Loop(initial_tref, self_ref, step) =>
      self.materialize_loop_table_decl(
        Some(decl.id),
        decl.relation.columns,
        initial_tref,
        self_ref,
        step,
        decl.relation.span,
      )
    ExternRef(parts) => {
      let from_sql = match self.quote_table_path(parts, decl.relation.span) {
        Ok(q) => q
        Err(e) => {
          let _ = self.active_table_decls.pop()
          return Err(e)
        }
      }
      let path_key = extern_table_path_key(parts)
      let mut has_wc = false
      for col in decl.relation.columns {
        match col {
          Wildcard => {
            has_wc = true
            break
          }
          Single(_) => ()
        }
      }
      let items : Array[SqlSelectItem] = []
      let pos_cols : Array[CtePosCol?] = []
      if has_wc || decl.relation.columns.is_empty() {
        items.push(Wildcard)
        for col in decl.relation.columns {
          match col {
            Wildcard => pos_cols.push(None)
            Single(Some(cname)) if !cname.is_empty() =>
              pos_cols.push(
                Some({
                  phys_name: cname,
                  projected_with_wildcard_same_name: false,
                  lost_affinity: false,
                  affinity_prov: ExternCol(path_key, ascii_to_lower(cname)),
                  collation_prov: HasCollation,
                }),
              )
            Single(_) => {
              let _ = self.active_table_decls.pop()
              return Err(
                SqlError::new(
                  InvalidIr,
                  "external table column cannot have an empty/anonymous name",
                  decl.relation.span,
                ),
              )
            }
          }
        }
        if pos_cols.is_empty() {
          pos_cols.push(None)
        }
      } else {
        let reserved = self.collect_reserved_internal_names()
        let used_names : Map[String, Bool] = Map([])
        for col in decl.relation.columns {
          match col {
            Single(Some(cname)) if !cname.is_empty() => {
              let q_src = match self.quote_ident(cname, decl.relation.span) {
                Ok(q) => q
                Err(e) => {
                  let _ = self.active_table_decls.pop()
                  return Err(e)
                }
              }
              let phys_name = if !used_names.contains(ascii_to_lower(cname)) {
                used_names.set(ascii_to_lower(cname), true)
                cname
              } else {
                self.alloc_internal_col_name(used_names, reserved)
              }
              let q_out = match
                self.quote_ident(phys_name, decl.relation.span) {
                Ok(q) => q
                Err(e) => {
                  let _ = self.active_table_decls.pop()
                  return Err(e)
                }
              }
              if phys_name == cname {
                items.push(Expr(q_src, None))
              } else {
                items.push(Expr(q_src, Some(q_out)))
              }
              pos_cols.push(
                Some({
                  phys_name,
                  projected_with_wildcard_same_name: false,
                  lost_affinity: false,
                  affinity_prov: ExternCol(path_key, ascii_to_lower(cname)),
                  collation_prov: HasCollation,
                }),
              )
            }
            _ => {
              let _ = self.active_table_decls.pop()
              return Err(
                SqlError::new(
                  InvalidIr,
                  "closed external table column must have a non-empty name",
                  decl.relation.span,
                ),
              )
            }
          }
        }
      }
      let cte_name = match self.alloc_cte_name(span) {
        Ok(n) => n
        Err(e) => {
          let _ = self.active_table_decls.pop()
          return Err(e)
        }
      }
      match
        self.push_cte(
          cte_name,
          Select({
            distinct_on: [],
            items,
            from: Some(from_sql),
            joins: [],
            wheres: [],
            group_by: [],
            havings: [],
            qualifies: [],
            order_by: [],
            pagination: NoPagination,
          }),
          false,
          span,
        ) {
        Ok(_) => ()
        Err(e) => {
          let _ = self.active_table_decls.pop()
          return Err(e)
        }
      }
      Ok({
        cte_name,
        pos_cols,
        unmat_sstring: NoUnmatSString,
        wildcard_has_extra_cols: false,
      })
    }
    Literal(col_names, rows) => {
      let (body, phys_names) = match
        self.build_literal_union_all_with_names(
          col_names,
          rows,
          true,
          decl.relation.span,
        ) {
        Ok(pair) => pair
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
      match self.push_cte(cte_name, body, false, span) {
        Ok(_) => ()
        Err(e) => {
          let _ = self.active_table_decls.pop()
          return Err(e)
        }
      }
      let pos_cols : Array[CtePosCol?] = []
      let mut any_sstring = false
      for i in 0..<col_names.length() {
        let cname = phys_names[i]
        let (aff, coll, col_has_ss, is_mixed) = literal_col_info(rows, i)
        if col_has_ss {
          any_sstring = true
        }
        pos_cols.push(
          Some({
            phys_name: cname,
            projected_with_wildcard_same_name: false,
            lost_affinity: self.dialect == Sqlite && is_mixed,
            affinity_prov: aff,
            collation_prov: coll,
          }),
        )
      }
      Ok({
        cte_name,
        pos_cols,
        unmat_sstring: if any_sstring {
          FlattenableUnmatSString
        } else {
          NoUnmatSString
        },
        wildcard_has_extra_cols: false,
      })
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
      // Keep `materialized: false` here so ordinary consumers (e.g. `from raw | take 1`)
      // do not force full materialization; record `FlattenableUnmatSString` so consumers
      // with multi-ref, `JOIN`, or set operations materialize branch-locally.
      match self.push_cte(cte_name, body, false, span) {
        Ok(_) => ()
        Err(e) => {
          let _ = self.active_table_decls.pop()
          return Err(e)
        }
      }
      Ok({
        cte_name,
        pos_cols: [None],
        unmat_sstring: FlattenableUnmatSString,
        wildcard_has_extra_cols: false,
      })
    }
    Pipeline(inner_trs) =>
      match
        self.plan_pipeline(
          inner_trs,
          decl.relation.span,
          true,
          force_alias_extra_singles,
          allow_drop_trailing_sort~,
        ) {
        Ok((body, pos_cols, needs_mat, unmat_ss, wc_has_extra)) => {
          let cte_name = match self.alloc_cte_name(span) {
            Ok(n) => n
            Err(e) => {
              let _ = self.active_table_decls.pop()
              return Err(e)
            }
          }
          match self.push_cte(cte_name, body, needs_mat, span) {
            Ok(_) => ()
            Err(e) => {
              let _ = self.active_table_decls.pop()
              return Err(e)
            }
          }
          Ok({
            cte_name,
            pos_cols,
            unmat_sstring: if needs_mat {
              NoUnmatSString
            } else {
              unmat_ss
            },
            wildcard_has_extra_cols: wc_has_extra,
          })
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
/// Returns `(body, positional_cte_columns, sqlite_needs_materialized, unmat_sstring)` where
/// `positional_cte_columns` is populated when `is_cte == true` to support positional
/// `TableDecl` column mapping in outer queries.
fn Planner::plan_pipeline(
  self : Planner,
  raw_transforms : Array[@rq.Transform],
  span : @syntax.Span,
  is_cte : Bool,
  force_alias_extra_singles : Bool,
  allow_drop_trailing_sort~ : Bool = false,
) -> Result[
  (SqlBody, Array[CtePosCol?], Bool, UnmatSStringKind, Bool),
  SqlError,
] {
  match self.validate_pipeline(raw_transforms, span) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  // Iteratively inline `From(tref)` pointing to a `Pipeline` `TableDecl` when:
  // 1. `decl` has an unconsumed trailing `Sort` (preserving sort order in both SQLite and ANSI SQL
  //    whether the consumer is closed or open), OR
  // 2. the consumer is open on `tref`'s wildcard and materializing the CTE would cause shadowing or `_expr_N` leakage, OR
  // 3. on SQLite top-level, `decl` is an open-wildcard `SetOp` (so `let u = (from a | append b) | from u` emits zero-CTE top-level UNION ALL).
  let mut transforms = raw_transforms
  let inlined_tref_map : Map[Int32, Int32] = Map([])
  let inlined_remapped_cids : Map[Int32, Bool] = Map([])
  let inlined_setop_trefs : Map[Int32, Array[Int32]] = Map([])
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
    let must_inline_for_closed_wc = !consumer_is_open &&
      table_decl_has_wildcard_and_singles(decl)
    let must_inline_for_window = table_decl_has_wildcard_and_singles(decl) &&
      self.table_decl_has_window(decl)
    let must_inline_for_open_setop = !is_cte &&
      self.dialect == Sqlite &&
      self.table_decl_is_open_setop(decl)
    if must_inline_for_sort ||
      must_inline_for_open ||
      must_inline_for_closed_wc ||
      must_inline_for_window ||
      must_inline_for_open_setop {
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
                  SetOp(_, _, _) if self.is_wildcard_cid(inner_cid) =>
                    match inlined_setop_trefs.get(inner_cid) {
                      Some(arr) => arr.push(tref.id)
                      None => inlined_setop_trefs.set(inner_cid, [tref.id])
                    }
                  LoopCol(_, _) if self.is_wildcard_cid(inner_cid) => {
                    for tr in inner_trs {
                      match tr {
                        From(inner_tref) | Join(_, inner_tref, _, _) =>
                          for pair in inner_tref.columns {
                            match pair {
                              (Wildcard, wc) if wc == inner_cid =>
                                match mapped_wc_target {
                                  None => mapped_wc_target = Some(inner_tref.id)
                                  Some(prev) if prev == inner_tref.id => ()
                                  Some(_) => multi_wc_targets = true
                                }
                              _ => ()
                            }
                          }
                        _ => ()
                      }
                    }
                    match inlined_setop_trefs.get(inner_cid) {
                      Some(arr) => arr.push(tref.id)
                      None => inlined_setop_trefs.set(inner_cid, [tref.id])
                    }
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
            false,
            initial_decl.relation.span,
          ) {
          Ok(body) => return Ok((body, [], false, NoUnmatSString, false))
          Err(e) => return Err(e)
        }
      SString(parts) if is_passthrough_sstring_pipeline(
          initial_tref, transforms,
        ) =>
        match self.build_sstring_body(parts, initial_decl.relation.span) {
          Ok(body) =>
            return Ok((body, [], false, FlattenableUnmatSString, false))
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
      inlined_setop_trefs, span,
    ) {
    Ok(s) => s
    Err(e) => return Err(e)
  }
  transforms = match self.prepare_rank_pipeline(transforms, stage) {
    Ok(prepared) => prepared
    Err(e) => return Err(e)
  }
  // Walk intermediate transforms 1 ..< transforms.length() - 1.
  let mut cur = stage
  let pending_agg_computes : Array[@rq.Compute] = []
  let mut pending_agg_start_idx : Int32 = -1
  let mut pending_pre_setop_select : Array[Int32]? = None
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
        if self.dialect == Sqlite {
          match
            self.check_sqlite_lost_affinity_expr(cur, comp.expr, comp.span) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
        }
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
              !cur.distinct_on.is_empty() ||
              !cur.qualifies.is_empty() ||
              self.window_compute_depends_on_window(cur, comp, win) ||
              (
                !open_after &&
                window_compute_uses_sstring_stage_compute(cur, comp, win)
              )
            if need_split {
              cur = match
                self.split_stage_into_cte(
                  cur, transforms, i, open_after, true, span,
                ) {
                Ok(next) => next
                Err(e) => return Err(e)
              }
            }
            // Eagerly validate every window compute in the exact current stage scope
            // before any dead-column pruning so invalid windows (e.g. `lag (-1) salary`,
            // non-int frame, SQLite `stddev`) always emit identical diagnostics whether
            // selected or dropped downstream.
            let val_cids : Array[Int32] = []
            collect_compute_cids(comp, val_cids, Map([]))
            let base_val_ctx = self.build_stage_expr_ctx(
              cur,
              val_cids,
              None,
              false,
              !cur.joins.is_empty(),
              false,
              true,
            )
            let val_ctx : ExprRenderCtx = {
              ..base_val_ctx,
              validate_only: true,
            }
            match render_window_compute(comp, val_ctx) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
            cur.window_computes.set(comp.id, comp)
          }
          None =>
            if !cur.has_aggregate {
              // Row-local arithmetic can share the SELECT with LIMIT.
              // Keep other expressions on the original side of the boundary.
              let take_requires_split = cur.has_take &&
                (
                  !cur.window_computes.is_empty() ||
                  !is_simple_take_projection(comp.expr) ||
                  stage_expr_contains_any_sstring(cur, comp.expr, Map([]))
                )
              if take_requires_split ||
                !cur.distinct_on.is_empty() ||
                self.expr_reuses_window_compute(comp.expr, cur) ||
                (
                  !cur.qualifies.is_empty() &&
                  stage_expr_contains_any_sstring(cur, comp.expr, Map([]))
                ) {
                cur = match
                  self.split_stage_into_cte(
                    cur, transforms, i, open_after, true, span,
                  ) {
                  Ok(next) => next
                  Err(e) => return Err(e)
                }
              } else if !open_after &&
                self.expr_uses_stage_compute(comp.expr, cur) {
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
          !cur.window_computes.is_empty() ||
          !cur.distinct_on.is_empty() ||
          !cur.qualifies.is_empty()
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
        cur.has_local_order = false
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
        if self.dialect == Sqlite {
          match self.check_sqlite_lost_affinity_expr(cur, pred, pred.span) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
        }
        let open_after = self.stage_has_live_wildcard_before(
          transforms,
          i,
          cur.order_by,
        )
        if !cur.has_aggregate {
          if cur.has_take || !cur.distinct_on.is_empty() {
            cur = match
              self.split_stage_into_cte(
                cur, transforms, i, open_after, true, span,
              ) {
              Ok(next) => next
              Err(e) => return Err(e)
            }
            cur.wheres.push(pred)
          } else if supports_qualify(self.dialect) &&
            (!cur.window_computes.is_empty() || !cur.qualifies.is_empty()) &&
            !stage_expr_contains_any_sstring(cur, pred, Map([])) {
            cur.qualifies.push(pred)
          } else if !cur.window_computes.is_empty() || !cur.qualifies.is_empty() {
            cur = match
              self.split_stage_into_cte(
                cur, transforms, i, open_after, true, span,
              ) {
              Ok(next) => next
              Err(e) => return Err(e)
            }
            cur.wheres.push(pred)
          } else if !open_after && self.expr_uses_stage_compute(pred, cur) {
            cur = match
              self.split_stage_into_cte(cur, transforms, i, false, true, span) {
              Ok(next) => next
              Err(e) => return Err(e)
            }
            cur.wheres.push(pred)
          } else {
            cur.wheres.push(pred)
          }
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
        if sorts.is_empty() {
          // Clear-sort instruction (e.g. exiting `group`):
          // If the current stage already has a `Take` or `DISTINCT ON` bound to
          // `cur.order_by`, seal it into a CTE with `carry_sort = false` so the
          // consumed `ORDER BY ... LIMIT` is preserved inside the CTE while the
          // outer stage continues unsorted. Otherwise just clear `cur.order_by`.
          if cur.has_take || !cur.distinct_on.is_empty() {
            let open_after = self.stage_has_live_wildcard_before(
              transforms,
              i,
              [],
            )
            cur = match
              self.split_stage_into_cte(
                cur, transforms, i, open_after, false, span,
              ) {
              Ok(next) => next
              Err(e) => return Err(e)
            }
          }
          cur.order_by = []
          cur.has_local_order = false
        } else {
          let open_after = self.stage_has_live_wildcard_before(
            transforms,
            i,
            cur.order_by,
          )
          let sort_needs_win_split = self.window_sort_needs_pre_split(
            cur,
            sorts,
            transforms,
            i + 1,
            open_after,
            false,
            i,
            span,
          )
          if cur.has_take || !cur.distinct_on.is_empty() || sort_needs_win_split {
            cur = match
              self.split_stage_into_cte(
                cur, transforms, i, open_after, true, span,
              ) {
              Ok(next) => next
              Err(e) => return Err(e)
            }
          }
          cur.order_by = sorts
          cur.has_local_order = true
        }
      }
      Take(take) => {
        match ensure_no_pending_agg(span) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
        if !take.partition.is_empty() {
          let part_range = match
            eval_partition_take_range(take, self.dialect, span) {
            Ok(r) => r
            Err(e) => return Err(e)
          }
          let open_after = self.stage_has_live_wildcard_before(
            transforms,
            i + 1,
            cur.order_by,
          )
          let mut ptake_uses_sstring_sc = false
          for pcid in take.partition {
            if stage_cid_uses_sstring_compute(cur, pcid) {
              ptake_uses_sstring_sc = true
              break
            }
          }
          if !ptake_uses_sstring_sc {
            for cs in take.sort {
              if stage_cid_uses_sstring_compute(cur, cs.column) {
                ptake_uses_sstring_sc = true
                break
              }
            }
          }
          let mut ptake_has_pure_const = false
          if self.dialect == Postgres {
            for pcid in take.partition {
              if stage_cid_is_pure_constant(cur, pcid, span) {
                ptake_has_pure_const = true
                break
              }
            }
            if !ptake_has_pure_const {
              for cs in take.sort {
                if stage_cid_is_pure_constant(cur, cs.column, span) {
                  ptake_has_pure_const = true
                  break
                }
              }
            }
          }
          let can_pg_distinct_on = self.dialect == Postgres &&
            part_range is AtMost(1L) &&
            !ptake_has_pure_const &&
            !(open_after && ptake_uses_sstring_sc)
          let can_qualify_ptake = supports_qualify(self.dialect) &&
            !(part_range is NoOp) &&
            !(open_after && ptake_uses_sstring_sc)
          match part_range {
            NoOp => {
              // Validate partition/sort expressions without allocating a precursor CTE
              // when `take 1..` is a no-op (even right after a window or aggregate).
              let over_cids : Array[Int32] = []
              for pcid in take.partition {
                over_cids.push(pcid)
              }
              for cs in take.sort {
                over_cids.push(cs.column)
              }
              // When the current stage holds an unvalidated aggregate / post-aggregate compute
              // referenced by `take.partition` or `take.sort`, validate those expressions in
              // the original aggregate scope FIRST so dialect errors (e.g. SQLite `stddev`,
              // post-agg `math.floor`) are never swallowed by the `NoOp` fast path.
              if cur.has_aggregate {
                let agg_reach : Array[Int32] = []
                let agg_seen : Map[Int32, Bool] = Map([])
                let wl : Array[Int32] = []
                for ocid in over_cids {
                  if !agg_seen.contains(ocid) {
                    agg_seen.set(ocid, true)
                    agg_reach.push(ocid)
                    wl.push(ocid)
                  }
                }
                while !wl.is_empty() {
                  let cid = wl.pop().unwrap()
                  let next_expr : @rq.Expr? = match
                    cur.post_agg_computes.get(cid) {
                    Some(c) => Some(c.expr)
                    None =>
                      match cur.agg_computes.get(cid) {
                        Some(c) => Some(c.expr)
                        None =>
                          match cur.stage_computes.get(cid) {
                            Some(c) => Some(c.expr)
                            None => None
                          }
                      }
                  }
                  match next_expr {
                    Some(e) => {
                      let refs : Array[Int32] = []
                      let rseen : Map[Int32, Bool] = Map([])
                      collect_expr_cids(e, refs, rseen)
                      for rcid in refs {
                        if !agg_seen.contains(rcid) {
                          agg_seen.set(rcid, true)
                          agg_reach.push(rcid)
                          wl.push(rcid)
                        }
                      }
                    }
                    None => ()
                  }
                }
                let base_agg_ctx = self.build_stage_expr_ctx(
                  cur,
                  agg_reach,
                  None,
                  false,
                  !cur.joins.is_empty(),
                  true,
                  false,
                )
                let agg_val_ctx : ExprRenderCtx = {
                  ..base_agg_ctx,
                  validate_only: true,
                }
                for cid in agg_reach {
                  if cur.post_agg_computes.contains(cid) ||
                    cur.agg_computes.contains(cid) {
                    let cspan = match self.query.column_meta(cid) {
                      Some(m) => m.span
                      None => span
                    }
                    match
                      render_expr(
                        { kind: ColumnRef(cid), span: cspan, },
                        agg_val_ctx,
                      ) {
                      Ok(_) => ()
                      Err(e) => return Err(e)
                    }
                  }
                }
              }
              let base_ctx = self.build_stage_expr_ctx(
                cur,
                over_cids,
                None,
                false,
                !cur.joins.is_empty(),
                false,
                false,
              )
              // Already-validated window/aggregate columns from the current conceptual stage
              // would become plain CTE columns if materialized; bind them as synthetic source
              // columns so `OVER (...)` validation passes without splitting a redundant CTE.
              for wcid, _ in cur.window_computes {
                base_ctx.bindings.set(wcid, Source("_v", ""))
              }
              for acid, _ in cur.agg_computes {
                base_ctx.bindings.set(acid, Source("_v", ""))
              }
              for pacid, _ in cur.post_agg_computes {
                base_ctx.bindings.set(pacid, Source("_v", ""))
              }
              let noop_ctx : ExprRenderCtx = {
                ..base_ctx,
                validate_only: true,
              }
              let ph_order = if take.sort.is_empty() {
                unsorted_ranking_placeholder_order(
                  self.dialect,
                  "std.row_number",
                )
              } else {
                None
              }
              match
                render_over_clause(
                  take.partition,
                  take.sort,
                  None,
                  span,
                  noop_ctx,
                  placeholder_order=ph_order,
                ) {
                Ok(_) => continue
                Err(e) => return Err(e)
              }
            }
            _ => ()
          }
          if can_pg_distinct_on {
            // Check whether any `DISTINCT ON` partition key depends on a window function
            // (PostgreSQL forbids windows in `DISTINCT ON (...)`, whereas windows ARE permitted
            // in `SELECT` and `ORDER BY` after window evaluation!).
            let mut distinct_on_uses_window = false
            let mut distinct_order_win_uses_sstring = false
            if !cur.window_computes.is_empty() {
              for pcid in take.partition {
                if depends_on_window(cur, pcid) {
                  distinct_on_uses_window = true
                  break
                }
              }
              for cs in take.sort {
                if depends_on_window(cur, cs.column) &&
                  stage_expr_contains_any_sstring(
                    cur,
                    { kind: ColumnRef(cs.column), span, },
                    Map([]),
                  ) {
                  distinct_order_win_uses_sstring = true
                  break
                }
              }
            }
            // When `open_after` is true and a window exists in the current stage, splitting a CTE
            // projecting `*` + window column is forbidden by the open-wildcard guard; however, if
            // no `DISTINCT ON` key depends on a window (and no volatile s-string window is sorted),
            // PostgreSQL evaluates `WINDOW` before `DISTINCT ON` and permits window expressions in
            // both `SELECT` and `ORDER BY`, so we can attach `DISTINCT ON` directly without a CTE!
            let can_keep_open_window_stage = open_after &&
              !cur.window_computes.is_empty() &&
              !cur.has_take &&
              !cur.has_aggregate &&
              cur.distinct_on.is_empty() &&
              !ptake_uses_sstring_sc &&
              !distinct_on_uses_window &&
              !distinct_order_win_uses_sstring
            if !can_keep_open_window_stage &&
              (
                cur.has_take ||
                cur.has_aggregate ||
                !cur.window_computes.is_empty() ||
                !cur.distinct_on.is_empty() ||
                ptake_uses_sstring_sc
              ) {
              cur = match
                self.split_stage_into_cte(
                  cur, transforms, i, open_after, true, span,
                ) {
                Ok(next) => next
                Err(e) => return Err(e)
              }
            }
            // Build deduplicated `DISTINCT ON` keys and matching leftmost `ORDER BY`.
            let d_keys : Array[Int32] = []
            let seen_dk : Map[Int32, Bool] = Map([])
            for pcid in take.partition {
              if !seen_dk.contains(pcid) {
                seen_dk.set(pcid, true)
                d_keys.push(pcid)
              }
            }
            let d_order : Array[@rq.ColumnSort] = []
            let seen_ord : Map[Int32, Bool] = Map([])
            for pcid in d_keys {
              let mut dir : @rq.SortDirection = Asc
              for cs in take.sort {
                if cs.column == pcid {
                  dir = cs.direction
                  break
                }
              }
              d_order.push({ column: pcid, direction: dir, })
              seen_ord.set(pcid, true)
            }
            for cs in take.sort {
              if !seen_ord.contains(cs.column) {
                seen_ord.set(cs.column, true)
                d_order.push(cs)
              }
            }
            // Eagerly validate `DISTINCT ON` (windows disallowed) and `ORDER BY`
            // (windows permitted when kept in-stage on PostgreSQL).
            let val_cids : Array[Int32] = []
            for cs in d_order {
              val_cids.push(cs.column)
            }
            let base_key_val_ctx = self.build_stage_expr_ctx(
              cur,
              val_cids,
              None,
              false,
              !cur.joins.is_empty(),
              false,
              false,
            )
            let key_val_ctx : ExprRenderCtx = {
              ..base_key_val_ctx,
              validate_only: true,
            }
            for dcid in d_keys {
              let cspan = match self.query.column_meta(dcid) {
                Some(m) => m.span
                None => span
              }
              match
                render_expr(
                  { kind: ColumnRef(dcid), span: cspan, },
                  key_val_ctx,
                ) {
                Ok(_) => ()
                Err(e) => return Err(e)
              }
            }
            let base_ord_val_ctx = self.build_stage_expr_ctx(
              cur,
              val_cids,
              None,
              false,
              !cur.joins.is_empty(),
              false,
              !cur.window_computes.is_empty(),
            )
            let ord_val_ctx : ExprRenderCtx = {
              ..base_ord_val_ctx,
              validate_only: true,
            }
            for cs in d_order {
              let cspan = match self.query.column_meta(cs.column) {
                Some(m) => m.span
                None => span
              }
              match
                render_expr(
                  { kind: ColumnRef(cs.column), span: cspan, },
                  ord_val_ctx,
                ) {
                Ok(_) => ()
                Err(e) => return Err(e)
              }
            }
            let saved_outer_sort = cur.order_by.copy()
            cur.distinct_on = d_keys
            cur.distinct_on_order = d_order
            if !saved_outer_sort.is_empty() {
              // Materialize `DISTINCT ON` into a CTE so prior outer `sort` stays preserved.
              cur.order_by = saved_outer_sort
              cur = match
                self.split_stage_into_cte(
                  cur,
                  transforms,
                  i + 1,
                  open_after,
                  true,
                  span,
                ) {
                Ok(next) => next
                Err(e) => return Err(e)
              }
            }
            continue
          }
          if can_qualify_ptake {
            if cur.has_take ||
              cur.has_aggregate ||
              !cur.window_computes.is_empty() ||
              !cur.qualifies.is_empty() ||
              !cur.distinct_on.is_empty() ||
              ptake_uses_sstring_sc {
              cur = match
                self.split_stage_into_cte(
                  cur, transforms, i, open_after, true, span,
                ) {
                Ok(next) => next
                Err(e) => return Err(e)
              }
            }
            let rank_cid = self.alloc_synth_cid()
            let rank_comp : @rq.Compute = {
              id: rank_cid,
              expr: { kind: BuiltinCall("std.row_number", []), span, },
              window: Some({
                partition: take.partition.copy(),
                sort: take.sort.copy(),
                frame: None,
              }),
              is_aggregation: false,
              name: None,
              span,
            }
            let val_cids : Array[Int32] = []
            for pcid in take.partition {
              val_cids.push(pcid)
            }
            for cs in take.sort {
              val_cids.push(cs.column)
            }
            let base_val_ctx = self.build_stage_expr_ctx(
              cur,
              val_cids,
              None,
              false,
              !cur.joins.is_empty(),
              false,
              true,
            )
            let val_ctx : ExprRenderCtx = {
              ..base_val_ctx,
              validate_only: true,
            }
            match render_window_compute(rank_comp, val_ctx) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
            cur.window_computes.set(rank_cid, rank_comp)
            cur.qualifies.push(
              build_partition_take_pred(
                rank_cid,
                part_range,
                self.dialect,
                span,
              ),
            )
            continue
          }
          if cur.has_take ||
            cur.has_aggregate ||
            !cur.window_computes.is_empty() ||
            !cur.distinct_on.is_empty() ||
            !cur.qualifies.is_empty() ||
            ptake_uses_sstring_sc {
            cur = match
              self.split_stage_into_cte(
                cur, transforms, i, open_after, true, span,
              ) {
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
          let carried_sort = cur.order_by.copy()
          let after_live_cids = self.collect_live_cids(
            transforms,
            i + 1,
            carried_sort,
          )
          // Pin an unmaterialized SQLite `SString` source BEFORE building `over_ctx`
          // when `after_live_cids` + `over_cids` reference any source column multiple times
          // (or via weighted multi-eval builtins), so `ROW_NUMBER() OVER (...)` and projected
          // columns both read from the materialized barrier.
          let ptake_combined_cids : Array[Int32] = []
          for cid in after_live_cids {
            ptake_combined_cids.push(cid)
          }
          for cid in over_cids {
            ptake_combined_cids.push(cid)
          }
          cur = match
            self.maybe_pin_unmat_sstring_source(
              cur,
              ptake_combined_cids,
              cur.has_take,
              span,
            ) {
            Ok(s) => s
            Err(e) => return Err(e)
          }
          if open_after {
            let live_wc_cids : Array[Int32] = []
            for cid in after_live_cids {
              if self.is_wildcard_cid(cid) {
                live_wc_cids.push(cid)
              }
            }
            if live_wc_cids.is_empty() {
              for wc_cid, _ in cur.wildcard_cids {
                live_wc_cids.push(wc_cid)
              }
            }
            if live_wc_cids.length() >= 2 {
              return Err(
                SqlError::new(
                  UnsupportedFeature,
                  "partitioned `take` cannot split a CTE projecting multiple table wildcards (`t1.*, t2.*`)",
                  span,
                  hint="close the schema with an explicit `select { ... }`",
                ),
              )
            }
            if live_wc_cids.is_empty() {
              return Err(
                SqlError::new(
                  InvalidIr,
                  "expected wildcard column in open-schema partitioned `take`",
                  span,
                ),
              )
            }
            let wc_cid = live_wc_cids[0]
            let wc_tref_id = match self.resolve_wildcard_tref_id(cur, wc_cid) {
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
            let cte_proj_cids : Array[Int32] = []
            let projected_computes : Map[Int32, Bool] = Map([])
            let mut saw_wc = false
            for cid in after_live_cids {
              if cid == wc_cid {
                if !saw_wc {
                  saw_wc = true
                  cte_proj_cids.push(wc_cid)
                }
              } else if cur.stage_computes.contains(cid) ||
                cur.window_computes.contains(cid) {
                if !projected_computes.contains(cid) {
                  projected_computes.set(cid, true)
                  cte_proj_cids.push(cid)
                }
              }
            }
            if !saw_wc {
              cte_proj_cids.insert(0, wc_cid)
            }
            match
              self.check_open_multi_table_split_safe(
                cur, after_live_cids, wc_cid, wc_tref_id, projected_computes, span,
              ) {
              Ok(_) => ()
              Err(e) => return Err(e)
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
            let ph_order = if take.sort.is_empty() {
              unsorted_ranking_placeholder_order(self.dialect, "std.row_number")
            } else {
              None
            }
            let over_sql = match
              render_over_clause(
                take.partition,
                take.sort,
                None,
                span,
                over_ctx,
                placeholder_order=ph_order,
              ) {
              Ok(s) => s
              Err(e) => return Err(e)
            }
            match self.budget.charge_bytes(12, span) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
            let rn_sql = "ROW_NUMBER() " + over_sql
            let rank_cid = self.alloc_synth_cid()
            let cte_name = match self.alloc_cte_name(span) {
              Ok(n) => n
              Err(e) => return Err(e)
            }
            let q_cte = match self.quote_ident(cte_name, span) {
              Ok(q) => q
              Err(e) => return Err(e)
            }
            // Always isolate every projected compute in an open-`*` CTE with `_expr_k`
            // (`force_alias_extra_singles = true`) so unreferenced same-name base-table
            // columns can never silently shadow outer `WHERE`/`ORDER BY`/`derive` bindings.
            let (raw_cte_select, pos_cols, rank_phys_opt) = match
              self.render_stage_select(
                cur,
                cte_proj_cids,
                cur.has_take,
                true,
                true,
                false,
                Some((rn_sql, rank_cid)),
                span,
              ) {
              Ok(triple) => triple
              Err(e) => return Err(e)
            }
            let cte_select = match (self.dialect, part_range) {
              (Sqlite, AtMostParam(param_name)) => {
                let param_sql = match
                  validate_param_name(param_name, self.dialect, span) {
                  Ok(p) => p
                  Err(e) => return Err(e)
                }
                let guard_limit = "LIMIT CASE WHEN (SELECT 1 FROM (SELECT 1 LIMIT " +
                  param_sql +
                  ")) IS NOT NULL THEN -1 ELSE 0 END"
                match
                  self.budget.charge_bytes(utf8_byte_len(guard_limit), span) {
                  Ok(_) => ()
                  Err(e) => return Err(e)
                }
                { ..raw_cte_select, pagination: Trailing(guard_limit), }
              }
              _ => raw_cte_select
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
            match self.push_cte(cte_name, Select(cte_select), false, span) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
            let next_source_cols : Map[Int32, SourceColInfo] = Map([])
            for cid, info in cur.source_cols {
              let keep = if cur.joins.is_empty() {
                true
              } else {
                match info.owner_tref_id {
                  Some(tid) =>
                    resolve_inlined_tref_id(tid, cur.inlined_tref_map) ==
                    wc_tref_id
                  None => false
                }
              }
              if keep {
                next_source_cols.set(cid, { ..info, table_qualifier: q_cte, })
              }
            }
            for idx in 0..<cte_proj_cids.length() {
              let cid = cte_proj_cids[idx]
              if cid == wc_cid {
                continue
              }
              match pos_cols[idx] {
                Some(pcol) => {
                  let skip_wc = match self.query.column_meta(cid) {
                    Some(meta) =>
                      match meta.name {
                        Some(n) if !n.is_empty() => n == pcol.phys_name
                        _ => true
                      }
                    None => true
                  }
                  next_source_cols.set(cid, {
                    phys_name: pcol.phys_name,
                    table_qualifier: q_cte,
                    skip_when_wildcard_selected: skip_wc,
                    owner_tref_id: Some(wc_tref_id),
                    lost_affinity: pcol.lost_affinity,
                    affinity_prov: pcol.affinity_prov,
                    collation_prov: pcol.collation_prov,
                  })
                }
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
              lost_affinity: false,
              affinity_prov: KnownNone,
              collation_prov: NoCollation,
            })
            let next_active_tref_quals : Map[Int32, String] = Map([])
            if cur.joins.is_empty() {
              for id, _ in cur.active_tref_quals {
                next_active_tref_quals.set(id, q_cte)
              }
            } else {
              next_active_tref_quals.set(wc_tref_id, q_cte)
            }
            let next_inlined_map : Map[Int32, Int32] = Map([])
            for k, v in cur.inlined_tref_map {
              next_inlined_map.set(k, v)
            }
            let next_inlined_remapped : Map[Int32, Bool] = Map([])
            for k, v in cur.inlined_remapped_cids {
              next_inlined_remapped.set(k, v)
            }
            let next_wcs : Map[Int32, Int32] = Map([])
            let next_setop_wcs : Map[Int32, Int32] = Map([])
            if cur.joins.is_empty() {
              for cid, tid in cur.wildcard_cids {
                next_wcs.set(cid, tid)
              }
              for cid, tid in cur.setop_wc_owners {
                next_setop_wcs.set(cid, tid)
              }
            } else {
              next_wcs.set(wc_cid, wc_tref_id)
              match cur.setop_wc_owners.get(wc_cid) {
                Some(tid) => next_setop_wcs.set(wc_cid, tid)
                None => ()
              }
            }
            let next_wc_extra : Map[Int32, Bool] = Map([])
            if cur.joins.is_empty() {
              for tid, v in cur.wildcard_has_extra_cols {
                next_wc_extra.set(tid, v)
              }
            } else if cur.wildcard_has_extra_cols.contains(wc_tref_id) {
              next_wc_extra.set(wc_tref_id, true)
            }
            next_wc_extra.set(wc_tref_id, true)
            let ptake_unmat_ss : UnmatSStringKind = if cur.unmat_sstring_source !=
              NoUnmatSString ||
              stage_projects_sstring(cur, ptake_combined_cids, span) {
              CoroutineUnmatSString
            } else {
              NoUnmatSString
            }
            let next_stage = StageState::new_from_cte(
              cte_name,
              q_cte,
              next_source_cols,
              next_active_tref_quals,
              next_inlined_map,
              next_inlined_remapped,
              next_wcs,
              Map([]),
              carried_sort,
              setop_wc_owners=next_setop_wcs,
              inlined_setop_trefs=cur.inlined_setop_trefs,
              unmat_sstring_source=ptake_unmat_ss,
              wildcard_has_extra_cols=next_wc_extra,
            )
            next_stage.wheres.push(
              build_partition_take_pred(
                rank_cid,
                part_range,
                self.dialect,
                span,
              ),
            )
            cur = next_stage
            continue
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
          let ph_order = if take.sort.is_empty() {
            unsorted_ranking_placeholder_order(self.dialect, "std.row_number")
          } else {
            None
          }
          let over_sql = match
            render_over_clause(
              take.partition,
              take.sort,
              None,
              span,
              over_ctx,
              placeholder_order=ph_order,
            ) {
            Ok(s) => s
            Err(e) => return Err(e)
          }
          match self.budget.charge_bytes(12, span) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
          let rn_sql = "ROW_NUMBER() " + over_sql
          let rank_cid = self.alloc_synth_cid()
          let cte_name = match self.alloc_cte_name(span) {
            Ok(n) => n
            Err(e) => return Err(e)
          }
          let q_cte = match self.quote_ident(cte_name, span) {
            Ok(q) => q
            Err(e) => return Err(e)
          }
          let (raw_cte_select, pos_cols, rank_phys_opt) = match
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
          let cte_select = match (self.dialect, part_range) {
            (Sqlite, AtMostParam(param_name)) => {
              let param_sql = match
                validate_param_name(param_name, self.dialect, span) {
                Ok(p) => p
                Err(e) => return Err(e)
              }
              let guard_limit = "LIMIT CASE WHEN (SELECT 1 FROM (SELECT 1 LIMIT " +
                param_sql +
                ")) IS NOT NULL THEN -1 ELSE 0 END"
              match self.budget.charge_bytes(utf8_byte_len(guard_limit), span) {
                Ok(_) => ()
                Err(e) => return Err(e)
              }
              { ..raw_cte_select, pagination: Trailing(guard_limit), }
            }
            _ => raw_cte_select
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
          match self.push_cte(cte_name, Select(cte_select), false, span) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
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
                  lost_affinity: pcol.lost_affinity,
                  affinity_prov: pcol.affinity_prov,
                  collation_prov: pcol.collation_prov,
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
            lost_affinity: false,
            affinity_prov: KnownNone,
            collation_prov: NoCollation,
          })
          let ptake_unmat_ss : UnmatSStringKind = if cur.unmat_sstring_source !=
            NoUnmatSString ||
            stage_projects_sstring(cur, ptake_combined_cids, span) {
            CoroutineUnmatSString
          } else {
            NoUnmatSString
          }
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
            inlined_setop_trefs=cur.inlined_setop_trefs,
            unmat_sstring_source=ptake_unmat_ss,
          )
          next_stage.wheres.push(
            build_partition_take_pred(rank_cid, part_range, self.dialect, span),
          )
          cur = next_stage
          continue
        }
        let clause = match eval_take_clause(take, self.dialect, span) {
          Ok(c) => c
          Err(e) => return Err(e)
        }
        if cur.take is Some(previous) &&
          cur.distinct_on.is_empty() &&
          cur.qualifies.is_empty() &&
          !cur.has_aggregate &&
          cur.window_computes.is_empty() &&
          (take.sort.is_empty() || take.sort == cur.order_by) &&
          combine_take_clauses(previous, clause) is Some(combined) {
          cur.take = Some(combined)
          continue
        }
        let open_after = self.stage_has_live_wildcard_before(
          transforms,
          i,
          cur.order_by,
        )
        if cur.has_take || !cur.distinct_on.is_empty() {
          cur = match
            self.split_stage_into_cte(
              cur, transforms, i, open_after, true, span,
            ) {
            Ok(next) => next
            Err(e) => return Err(e)
          }
        }
        if !take.sort.is_empty() &&
          !cur.order_by.is_empty() &&
          cur.order_by != take.sort {
          return Err(
            SqlError::new(
              UnsupportedFeature,
              "`take` specifies a sort order that conflicts with an earlier `sort` in the same stage",
              span,
              hint="place the desired `sort` directly before `take`",
            ),
          )
        }
        let eff_sorts = if !take.sort.is_empty() {
          take.sort
        } else {
          cur.order_by
        }
        let is_real_take = match clause {
          NoOp => false
          _ => true
        }
        if self.window_sort_needs_pre_split(
            cur,
            eff_sorts,
            transforms,
            i + 1,
            open_after,
            is_real_take,
            i,
            span,
          ) {
          cur = match
            self.split_stage_into_cte(
              cur, transforms, i, open_after, true, span,
            ) {
            Ok(next) => next
            Err(e) => return Err(e)
          }
        }
        if !take.sort.is_empty() && cur.order_by.is_empty() {
          cur.order_by = take.sort
          cur.has_local_order = true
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
        if i + 1 < last_idx {
          match transforms[i + 1] {
            SetOp(_, _, _, _) => {
              // Fuse pre-`SetOp` shape-preserving `Select` directly into `apply_setop_transform`
              // so zero-CTE top-level `append` never spends a CTE budget on a shape marker.
              pending_pre_setop_select = Some(mid_cids)
              continue
            }
            _ => ()
          }
        }
        // Intermediate non-final `Select` splits a CTE boundary.
        cur = match
          self.split_intermediate_select(cur, mid_cids, transforms, i, span) {
          Ok(next) => next
          Err(e) => return Err(e)
        }
      }
      SetOp(kind, bottom_tref, mapping, sspan) => {
        match ensure_no_pending_agg(sspan) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
        let pre_sel = pending_pre_setop_select
        pending_pre_setop_select = None
        match
          self.apply_setop_transform(
            cur, kind, bottom_tref, mapping, pre_sel, transforms, i, last_idx, is_cte,
            sspan,
          ) {
          Ok(Done(body, pos_cols, needs_mat, has_unmat_ss)) =>
            return Ok((body, pos_cols, needs_mat, has_unmat_ss, false))
          Ok(Continue(next)) => cur = next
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
  // Preserve hidden sort columns when this projection establishes its own
  // limited ordering. An inherited order already has its columns in the input
  // CTE, so the final projection can use them directly.
  if !is_cte &&
    cur.has_take &&
    cur.has_local_order &&
    cur.order_by.iter().any(fn(sort) { !final_cids.contains(sort.column) }) &&
    !final_cids.iter().any(fn(cid) { self.is_wildcard_cid(cid) }) &&
    raw_transforms.last() is Some(Select(original_outputs)) &&
    original_outputs
    .iter()
    .any(fn(cid) { cur.stage_computes.get(cid) is Some({ name: None, .. }) }) {
    cur = match
      self.split_stage_into_cte(cur, transforms, last_idx, false, true, span) {
      Ok(next) => next
      Err(e) => return Err(e)
    }
  }
  if !cur.window_computes.is_empty() {
    let open_at_end = self.stage_has_live_wildcard_before(
      transforms,
      last_idx,
      cur.order_by,
    )
    let win_uses : Map[Int32, Int32] = Map([])
    for cid in final_cids {
      count_stage_window_uses(cur, self.dialect, cid, win_uses)
    }
    let emit_order_at_end = !is_cte || cur.has_take
    // BigQuery requires an analytic function in `SELECT` or `QUALIFY` (not solely in `ORDER BY`).
    // When `QUALIFY` is active and the only live window usage is in `ORDER BY`, split a CTE
    // projecting the window sort column(s) so `QUALIFY` runs after windowing and outer `ORDER BY` hides them.
    let mut need_qualify_order_split = false
    if !is_cte &&
      !cur.qualifies.is_empty() &&
      emit_order_at_end &&
      cur.distinct_on.is_empty() {
      let mut has_win_in_sel_or_qual = false
      for cid in final_cids {
        if depends_on_window(cur, cid) {
          has_win_in_sel_or_qual = true
          break
        }
      }
      if !has_win_in_sel_or_qual {
        for pred in cur.qualifies {
          if expr_depends_on_window(cur, pred) {
            has_win_in_sel_or_qual = true
            break
          }
        }
      }
      if !has_win_in_sel_or_qual {
        for cs in cur.order_by {
          if depends_on_window(cur, cs.column) {
            need_qualify_order_split = true
            break
          }
        }
      }
    }
    if emit_order_at_end {
      if self.dialect == Sqlite || open_at_end || !cur.joins.is_empty() {
        for cs in cur.order_by {
          count_stage_window_uses(cur, self.dialect, cs.column, win_uses)
        }
      } else {
        let direct_proj : Map[Int32, Bool] = Map([])
        for fcid in final_cids {
          direct_proj.set(fcid, true)
        }
        for cs in cur.order_by {
          if !direct_proj.contains(cs.column) {
            count_stage_window_uses(cur, self.dialect, cs.column, win_uses)
          }
        }
      }
    }
    let mut shared_win_in_final = false
    for _, cnt in win_uses {
      if cnt >= 2 {
        shared_win_in_final = true
        break
      }
    }
    if shared_win_in_final || need_qualify_order_split {
      cur = match
        self.split_stage_into_cte(
          cur, transforms, last_idx, open_at_end, true, span,
        ) {
        Ok(next) => next
        Err(e) => return Err(e)
      }
    }
  }
  if is_cte &&
    !allow_drop_trailing_sort &&
    !cur.has_take &&
    !cur.order_by.is_empty() {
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
    let q_cte = match self.quote_ident(cte_name, span) {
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
    match self.push_cte(cte_name, Select(inner_sel), false, span) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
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
            lost_affinity: pcol.lost_affinity,
            affinity_prov: pcol.affinity_prov,
            collation_prov: pcol.collation_prov,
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
    let inner_unmat_ss = classify_stage_cte_unmat_sstring(
      cur, inner_cids, false, span,
    )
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
      unmat_sstring_source=inner_unmat_ss,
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
    let outer_unmat_ss = classify_stage_cte_unmat_sstring(
      outer_stage, final_cids, false, span,
    )
    return Ok((Select(outer_sel), outer_pos_cols, false, outer_unmat_ss, false))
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
  let needs_mat = if is_cte {
    self.cte_needs_sqlite_materialized(cur, final_cids, span)
  } else {
    false
  }
  let unmat_ss = classify_stage_cte_unmat_sstring(
    cur, final_cids, needs_mat, span,
  )
  let mut out_wc_has_extra = false
  for cid in final_cids {
    if self.is_wildcard_cid(cid) {
      match self.resolve_wildcard_tref_id(cur, cid) {
        Some(tid) if cur.wildcard_has_extra_cols.contains(tid) =>
          out_wc_has_extra = true
        _ => ()
      }
      if sel.items.length() > 1 {
        out_wc_has_extra = true
      }
    }
  }
  Ok((Select(sel), pos_cols, needs_mat, unmat_ss, out_wc_has_extra))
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
  inlined_setop_trefs : Map[Int32, Array[Int32]],
  span : @syntax.Span,
) -> Result[StageState, SqlError] {
  let source_cols : Map[Int32, SourceColInfo] = Map([])
  let used_stage_aliases : Map[String, Bool] = Map([])
  let active_tref_quals : Map[Int32, String] = Map([])
  let wildcard_cids : Map[Int32, Int32] = Map([])
  match decl.relation.kind {
    ExternRef(parts) => {
      let q_path = match self.quote_table_path(parts, decl.relation.span) {
        Ok(q) => q
        Err(e) => return Err(e)
      }
      let path_key = extern_table_path_key(parts)
      let last_seg = parts[parts.length() - 1]
      let preferred_raw = match tref.name {
        Some(n) if !n.is_empty() => n
        _ => last_seg
      }
      let (raw_alias, q_alias) = match
        alloc_stage_alias(
          used_stage_aliases,
          preferred_raw,
          self.dialect,
          decl.relation.span,
        ) {
        Ok(pair) => pair
        Err(e) => return Err(e)
      }
      let from_sql = if parts.length() == 1 && raw_alias == last_seg {
        q_path
      } else {
        format_table_alias(q_path, q_alias, self.dialect)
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
              lost_affinity: false,
              affinity_prov: ExternCol(path_key, ascii_to_lower(col_name)),
              collation_prov: HasCollation,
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
        has_join_on_sstring: false,
        used_stage_aliases,
        active_tref_quals,
        inlined_tref_map,
        inlined_remapped_cids,
        setop_wc_owners: Map([]),
        inlined_setop_trefs,
        unmat_sstring_source: NoUnmatSString,
        source_cols,
        wildcard_cids,
        wildcard_has_extra_cols: Map([]),
        stage_computes: Map([]),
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
        order_by: [],
        has_local_order: false,
        take: None,
        has_take: false,
      })
    }
    Literal(_, _) | SString(_) | Pipeline(_) | Loop(_, _, _) => {
      if decl.relation.kind is Loop(_, _, _) {
        for pair in tref.columns {
          let (_, cid) = pair
          match self.validate_setop_origin_acyclic(cid, span) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
        }
      }
      let force_alias_extra = consumer_is_closed &&
        table_decl_has_wildcard_and_singles(decl)
      let mat = match
        self.materialize_table_decl(decl, force_alias_extra, span) {
        Ok(m) => m
        Err(e) => return Err(e)
      }
      let (_, q_cte) = match
        alloc_stage_alias(used_stage_aliases, mat.cte_name, self.dialect, span) {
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
                lost_affinity: pcol.lost_affinity,
                affinity_prov: pcol.affinity_prov,
                collation_prov: pcol.collation_prov,
              })
            (Single(Some(cname)), None) =>
              source_cols.set(cid, {
                phys_name: cname,
                table_qualifier: q_cte,
                skip_when_wildcard_selected: false,
                owner_tref_id: Some(tref.id),
                lost_affinity: false,
                affinity_prov: Unknown,
                collation_prov: HasCollation,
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
                lost_affinity: false,
                affinity_prov: self.decl_wildcard_col_affinity(decl, cname),
                collation_prov: HasCollation,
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
      let wildcard_has_extra_cols : Map[Int32, Bool] = Map([])
      if mat.wildcard_has_extra_cols {
        wildcard_has_extra_cols.set(tref.id, true)
      }
      Ok({
        from_sql: q_cte,
        joins: [],
        has_join_on_sstring: false,
        used_stage_aliases,
        active_tref_quals,
        inlined_tref_map,
        inlined_remapped_cids,
        setop_wc_owners: Map([]),
        inlined_setop_trefs,
        unmat_sstring_source: mat.unmat_sstring,
        source_cols,
        wildcard_cids,
        wildcard_has_extra_cols,
        stage_computes: Map([]),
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
        order_by: [],
        has_local_order: false,
        take: None,
        has_take: false,
      })
    }
  }
}

///|
/// Classify whether `expr` references columns from the left stage, the newly joined `right_tref`,
/// or a raw `SString` (expanding in-stage computes cycle-safely).
fn Planner::expr_join_sides(
  self : Planner,
  stage : StageState,
  right_tref_id : Int32,
  expr : @rq.Expr,
  visiting : Array[Int32],
) -> (Bool, Bool, Bool) {
  let merge = fn(
    a : (Bool, Bool, Bool),
    b : (Bool, Bool, Bool),
  ) -> (Bool, Bool, Bool) {
    (a.0 || b.0, a.1 || b.1, a.2 || b.2)
  }
  match expr.kind {
    ColumnRef(cid) => {
      if visiting.contains(cid) {
        return (false, false, false)
      }
      match stage.stage_computes.get(cid) {
        Some(comp) => {
          visiting.push(cid)
          let r = self.expr_join_sides(
            stage,
            right_tref_id,
            comp.expr,
            visiting,
          )
          let _ = visiting.pop()
          return r
        }
        None => ()
      }
      let is_right = match stage.source_cols.get(cid) {
        Some(info) =>
          match info.owner_tref_id {
            Some(tid) =>
              resolve_inlined_tref_id(tid, stage.inlined_tref_map) ==
              right_tref_id
            None => false
          }
        None =>
          match self.query.column_meta(cid) {
            Some(meta) =>
              match meta.origin {
                TableColumn(_, tid, _) =>
                  resolve_inlined_tref_id(tid, stage.inlined_tref_map) ==
                  right_tref_id
                _ => false
              }
            None => false
          }
      }
      if is_right {
        (false, true, false)
      } else {
        (true, false, false)
      }
    }
    Literal(_) | Param(_) => (false, false, false)
    Unary(_, inner) | Cast(inner, _) =>
      self.expr_join_sides(stage, right_tref_id, inner, visiting)
    Binary(_, l, r) =>
      merge(
        self.expr_join_sides(stage, right_tref_id, l, visiting),
        self.expr_join_sides(stage, right_tref_id, r, visiting),
      )
    BuiltinCall(_, args) | Array(args) => {
      let mut acc = (false, false, false)
      for a in args {
        acc = merge(
          acc,
          self.expr_join_sides(stage, right_tref_id, a, visiting),
        )
      }
      acc
    }
    Case(branches, otherwise) => {
      let mut acc = (false, false, false)
      for br in branches {
        let (c, v) = br
        acc = merge(
          acc,
          self.expr_join_sides(stage, right_tref_id, c, visiting),
        )
        acc = merge(
          acc,
          self.expr_join_sides(stage, right_tref_id, v, visiting),
        )
      }
      match otherwise {
        Some(o) =>
          merge(acc, self.expr_join_sides(stage, right_tref_id, o, visiting))
        None => acc
      }
    }
    SString(parts) => {
      let mut acc = (false, false, true)
      for p in parts {
        match p {
          Literal(_) => ()
          Expr(e, _) =>
            acc = merge(
              acc,
              self.expr_join_sides(stage, right_tref_id, e, visiting),
            )
        }
      }
      acc
    }
    FString(parts) => {
      let mut acc = (false, false, false)
      for p in parts {
        match p {
          Literal(_) => ()
          Expr(e, _) =>
            acc = merge(
              acc,
              self.expr_join_sides(stage, right_tref_id, e, visiting),
            )
        }
      }
      acc
    }
    Range(s_opt, e_opt) => {
      let mut acc = (false, false, false)
      match s_opt {
        Some(s) =>
          acc = merge(
            acc,
            self.expr_join_sides(stage, right_tref_id, s, visiting),
          )
        None => ()
      }
      match e_opt {
        Some(e) =>
          acc = merge(
            acc,
            self.expr_join_sides(stage, right_tref_id, e, visiting),
          )
        None => ()
      }
      acc
    }
  }
}

///|
/// Return `Some(span)` of the first conjunct in `cond` that references both left and right
/// tables via a non-equality expression (e.g. `a.ts < b.ts`, `a.id == b.id || a.k == b.k`).
fn Planner::find_cross_table_non_equi_span(
  self : Planner,
  stage : StageState,
  right_tref_id : Int32,
  cond : @rq.Expr,
) -> @syntax.Span? {
  match cond.kind {
    Binary(And, a, b) =>
      match self.find_cross_table_non_equi_span(stage, right_tref_id, a) {
        Some(sp) => Some(sp)
        None => self.find_cross_table_non_equi_span(stage, right_tref_id, b)
      }
    _ => {
      let (uses_l, uses_r, _) = self.expr_join_sides(
        stage,
        right_tref_id,
        cond,
        [],
      )
      if uses_l && uses_r {
        match cond.kind {
          Binary(Eq, lhs, rhs) => {
            let (ll, lr, _) = self.expr_join_sides(stage, right_tref_id, lhs, [])
            let (rl, rr, _) = self.expr_join_sides(stage, right_tref_id, rhs, [])
            if (ll && !lr && !rl && rr) || (!ll && lr && rl && !rr) {
              return None
            }
          }
          _ => ()
        }
        Some(cond.span)
      } else {
        None
      }
    }
  }
}

///|
/// ClickHouse 25.8 rejects cross-table non-equality conditions in `JOIN ... ON` whenever
/// query-level `SETTINGS join_use_nulls = 1` is active (triggered by any outer join in the query).
/// Fail closed on cross-table non-equality outer joins immediately, and track non-equi `INNER JOIN`s
/// so `plan_query` rejects any query combining an outer join with a non-equi `INNER JOIN`.
fn Planner::check_clickhouse_outer_join_cond(
  self : Planner,
  stage : StageState,
  side : @rq.JoinSide,
  right_tref_id : Int32,
  cond : @rq.Expr,
) -> Result[Unit, SqlError] {
  if self.dialect != Clickhouse {
    return Ok(())
  }
  let bad_opt = self.find_cross_table_non_equi_span(stage, right_tref_id, cond)
  if side == Inner {
    match bad_opt {
      Some(sp) =>
        if self.ch_non_equi_join_span is None {
          self.ch_non_equi_join_span = Some(sp)
        }
      None => ()
    }
    return Ok(())
  }
  self.has_ch_outer_join = true
  match bad_opt {
    Some(sp) =>
      Err(
        SqlError::new(
          UnsupportedFeature,
          "ClickHouse outer join (`\{side.as_str()}`) with cross-table non-equality condition in `ON` is not supported with `SETTINGS join_use_nulls = 1`",
          sp,
          hint="join on equality keys first and apply cross-table inequalities in a subsequent `filter`, or use `join side:inner`",
        ),
      )
    None => Ok(())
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
  if side == Full && self.dialect == Mysql {
    return Err(
      SqlError::new(
        UnsupportedFeature,
        "`FULL OUTER JOIN` (`join side:full`) is not supported in `sql.mysql`",
        jspan,
        hint="emulate a full outer join using `join side:left` combined with `append`",
      ),
    )
  }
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
    !cur.distinct_on.is_empty() ||
    !cur.qualifies.is_empty() ||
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
  if self.dialect == Sqlite &&
    cur.unmat_sstring_source != NoUnmatSString &&
    cur.joins.is_empty() {
    cur = match self.pin_unmat_sstring_source(cur, jspan) {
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
    ExternRef(parts) => {
      let q_path = match
        self.quote_table_path(parts, right_decl.relation.span) {
        Ok(q) => q
        Err(e) => return Err(e)
      }
      let path_key = extern_table_path_key(parts)
      let last_seg = parts[parts.length() - 1]
      let preferred_raw = match right_tref.name {
        Some(n) if !n.is_empty() => n
        _ => last_seg
      }
      let (raw_alias, q_alias) = match
        alloc_stage_alias(
          cur.used_stage_aliases,
          preferred_raw,
          self.dialect,
          right_decl.relation.span,
        ) {
        Ok(pair) => pair
        Err(e) => return Err(e)
      }
      let table_sql = if parts.length() == 1 && raw_alias == last_seg {
        q_path
      } else {
        format_table_alias(q_path, q_alias, self.dialect)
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
              lost_affinity: false,
              affinity_prov: ExternCol(path_key, ascii_to_lower(col_name)),
              collation_prov: HasCollation,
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
    Literal(_, _) | SString(_) | Pipeline(_) | Loop(_, _, _) => {
      if right_decl.relation.kind is Loop(_, _, _) {
        for pair in right_tref.columns {
          let (_, cid) = pair
          match self.validate_setop_origin_acyclic(cid, jspan) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
        }
      }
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
      if right_has_wc_and_singles && self.table_decl_has_window(right_decl) {
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "right-hand table of `join` exposes wildcard plus window columns on an unknown-schema table",
            jspan,
            hint="close the joined table with an explicit `select { ... }`",
          ),
        )
      }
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
      let mut join_cte_name = mat.cte_name
      if self.dialect == Sqlite && mat.unmat_sstring != NoUnmatSString {
        // Pin a branch-local `AS MATERIALIZED` barrier for the joined `SString` CTE
        // (including live-window coroutine CTEs whose coroutine SQLite would restart
        // per outer row in nested-loop joins) without mutating the shared `TableDecl` cache.
        let q_orig = match self.quote_ident(mat.cte_name, jspan) {
          Ok(q) => q
          Err(e) => return Err(e)
        }
        let r_mat_cte = match self.alloc_cte_name(jspan) {
          Ok(n) => n
          Err(e) => return Err(e)
        }
        match
          self.push_cte(
            r_mat_cte,
            Select({
              distinct_on: [],
              items: [Wildcard],
              from: Some(q_orig),
              joins: [],
              wheres: [],
              group_by: [],
              havings: [],
              qualifies: [],
              order_by: [],
              pagination: NoPagination,
            }),
            true,
            jspan,
          ) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
        join_cte_name = r_mat_cte
      } else if mat.unmat_sstring != NoUnmatSString {
        cur.unmat_sstring_source = merge_unmat_sstring(
          cur.unmat_sstring_source,
          mat.unmat_sstring,
        )
      }
      let q_cte = match self.quote_ident(join_cte_name, jspan) {
        Ok(q) => q
        Err(e) => return Err(e)
      }
      let preferred_raw = match right_tref.name {
        Some(n) if !n.is_empty() => n
        _ => join_cte_name
      }
      let (raw_alias, q_alias) = match
        alloc_stage_alias(
          cur.used_stage_aliases,
          preferred_raw,
          self.dialect,
          jspan,
        ) {
        Ok(pair) => pair
        Err(e) => return Err(e)
      }
      let table_sql = if raw_alias == join_cte_name {
        q_cte
      } else {
        format_table_alias(q_cte, q_alias, self.dialect)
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
        if mat.wildcard_has_extra_cols {
          cur.wildcard_has_extra_cols.set(right_tref.id, true)
        }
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
                lost_affinity: pcol.lost_affinity,
                affinity_prov: pcol.affinity_prov,
                collation_prov: pcol.collation_prov,
              })
            (Single(Some(cname)), None) =>
              cur.source_cols.set(cid, {
                phys_name: cname,
                table_qualifier: q_alias,
                skip_when_wildcard_selected: false,
                owner_tref_id: Some(right_tref.id),
                lost_affinity: false,
                affinity_prov: Unknown,
                collation_prov: HasCollation,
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
                lost_affinity: false,
                affinity_prov: self.decl_wildcard_col_affinity(
                  right_decl, cname,
                ),
                collation_prov: HasCollation,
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
  if self.dialect == Sqlite {
    match self.check_sqlite_lost_affinity_expr(cur, cond, jspan) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
  }
  match self.check_clickhouse_outer_join_cond(cur, side, right_tref.id, cond) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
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
    context=Predicate,
  )
  let on_r = match render_expr(cond, on_ctx) {
    Ok(r) => r
    Err(e) => return Err(e)
  }
  cur.joins.push({
    side,
    is_cross: false,
    table_sql: right_table_sql,
    on_sql: on_r.sql,
  })
  if stage_expr_contains_any_sstring(cur, cond, Map([])) {
    cur.has_join_on_sstring = true
  }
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
/// Check whether a new window `Compute` (its function expression, `partition`, `sort`,
/// `frame`, or private `rank_exec_deps`) directly or indirectly references any existing
/// window in `stage.window_computes`.
fn Planner::window_compute_depends_on_window(
  self : Planner,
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
  match self.rank_exec_deps.get(comp.id) {
    Some(win_deps) =>
      for dep_cid in win_deps {
        if depends_on_window(stage, dep_cid) {
          return true
        }
      }
    None => ()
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
/// Return `true` when `stage` projects at least one live window function on `proj_cids`,
/// which SQLite executes as a coroutine (never flattened in a single scan, though restarted
/// per outer row if scanned inside a `JOIN` nested loop).
fn stage_cte_has_live_window(
  stage : StageState,
  proj_cids : Array[Int32],
) -> Bool {
  if stage.window_computes.is_empty() {
    return false
  }
  for cid in proj_cids {
    if depends_on_window(stage, cid) {
      return true
    }
  }
  false
}

///|
/// Classify the unmaterialized `SString` state exposed by a CTE emitted from `stage`
/// projecting `proj_cids` with `was_mat` (`AS MATERIALIZED`).
fn classify_stage_cte_unmat_sstring(
  stage : StageState,
  proj_cids : Array[Int32],
  was_mat : Bool,
  span : @syntax.Span,
) -> UnmatSStringKind {
  if was_mat {
    return NoUnmatSString
  }
  let own_ss = stage_projects_sstring(stage, proj_cids, span)
  if !own_ss && stage.unmat_sstring_source == NoUnmatSString {
    return NoUnmatSString
  }
  if stage_cte_has_live_window(stage, proj_cids) {
    return CoroutineUnmatSString
  }
  if own_ss || stage.unmat_sstring_source == FlattenableUnmatSString {
    FlattenableUnmatSString
  } else {
    CoroutineUnmatSString
  }
}

///|
/// Return `true` when `stage` produces a non-aggregate, non-live-window CTE on SQLite
/// (including `LIMIT`/`OFFSET` CTEs, which SQLite 3.53+ can flatten into an outer CTE and
/// rewrite `ORDER BY alias` into a second expression evaluation) whose projected expressions,
/// `WHERE`, `JOIN ON`, or `LIMIT`-paired `ORDER BY` contain a raw `SString` (potentially
/// volatile UDF), requiring `AS MATERIALIZED` so SQLite evaluates it once per input row.
fn Planner::cte_needs_sqlite_materialized(
  self : Planner,
  stage : StageState,
  proj_cids : Array[Int32],
  span : @syntax.Span,
) -> Bool {
  if self.dialect != Sqlite || stage.has_aggregate {
    return false
  }
  if !stage.window_computes.is_empty() {
    for cid in proj_cids {
      if depends_on_window(stage, cid) {
        return false
      }
    }
    if stage.has_take {
      for cs in stage.order_by {
        if depends_on_window(stage, cs.column) {
          return false
        }
      }
    }
  }
  if stage.has_join_on_sstring {
    return true
  }
  for pred in stage.wheres {
    if expr_contains_sstring(pred, stage.stage_computes, []) {
      return true
    }
  }
  if stage.has_take {
    for cs in stage.order_by {
      if expr_contains_sstring(
          { kind: ColumnRef(cs.column), span, },
          stage.stage_computes,
          [],
        ) {
        return true
      }
    }
  }
  for cid in proj_cids {
    if expr_contains_sstring(
        { kind: ColumnRef(cid), span, },
        stage.stage_computes,
        [],
      ) {
      return true
    }
  }
  false
}

///|
/// Check whether `cid` belongs to `stage.stage_computes` and transitively contains an `SString`.
fn stage_cid_uses_sstring_compute(stage : StageState, cid : Int32) -> Bool {
  if stage.stage_computes.is_empty() {
    return false
  }
  match stage.stage_computes.get(cid) {
    Some(comp) => expr_contains_sstring(comp.expr, stage.stage_computes, [cid])
    None => false
  }
}

///|
/// Check whether `expr` references any `stage_compute` that transitively contains an `SString`.
fn stage_expr_uses_sstring_compute(stage : StageState, expr : @rq.Expr) -> Bool {
  if stage.stage_computes.is_empty() {
    return false
  }
  let refs : Array[Int32] = []
  let seen : Map[Int32, Bool] = Map([])
  collect_expr_cids(expr, refs, seen)
  for cid in refs {
    if stage_cid_uses_sstring_compute(stage, cid) {
      return true
    }
  }
  false
}

///|
/// Check whether a window `Compute` (`comp.expr`, `win.partition`, `win.sort`, or `win.frame`)
/// references any `stage_compute` containing an `SString` (potentially volatile expression).
fn window_compute_uses_sstring_stage_compute(
  stage : StageState,
  comp : @rq.Compute,
  win : @rq.Window,
) -> Bool {
  if stage.stage_computes.is_empty() {
    return false
  }
  if stage_expr_uses_sstring_compute(stage, comp.expr) {
    return true
  }
  for pcid in win.partition {
    if stage_cid_uses_sstring_compute(stage, pcid) {
      return true
    }
  }
  for cs in win.sort {
    if stage_cid_uses_sstring_compute(stage, cs.column) {
      return true
    }
  }
  match win.frame {
    Some(wf) => {
      match wf.start {
        Some(se) =>
          if stage_expr_uses_sstring_compute(stage, se) {
            return true
          }
        None => ()
      }
      match wf.end {
        Some(ee) =>
          if stage_expr_uses_sstring_compute(stage, ee) {
            return true
          }
        None => ()
      }
    }
    None => ()
  }
  false
}

///|
/// Recursively count weighted transitive evaluations of each window `cid` in `stage.window_computes`
/// reachable from `cid` through `stage.stage_computes` (with cycle guard).
fn count_stage_window_uses_inner(
  stage : StageState,
  dialect : Dialect,
  cid : Int32,
  weight : Int32,
  win_uses : Map[Int32, Int32],
  stack : Array[Int32],
) -> Unit {
  if weight <= 0 {
    return
  }
  if stage.window_computes.contains(cid) {
    let prev = win_uses.get(cid).unwrap_or(0)
    win_uses.set(cid, sat_add_pos(prev, weight))
    return
  }
  match stage.stage_computes.get(cid) {
    Some(comp) => {
      if stack.contains(cid) {
        return
      }
      stack.push(cid)
      let child_counts : Map[Int32, Int32] = Map([])
      count_expr_cid_refs(comp.expr, dialect, child_counts)
      for rcid, mult in child_counts {
        count_stage_window_uses_inner(
          stage,
          dialect,
          rcid,
          sat_mul_pos(weight, mult),
          win_uses,
          stack,
        )
      }
      let _ = stack.pop()
    }
    None => ()
  }
}

///|
fn count_stage_window_uses(
  stage : StageState,
  dialect : Dialect,
  cid : Int32,
  win_uses : Map[Int32, Int32],
) -> Unit {
  count_stage_window_uses_inner(stage, dialect, cid, 1, win_uses, [])
}

///|
/// Check whether any window `cid` in `sort_win_cids` is referenced directly or transitively
/// (through `stage.stage_computes` and downstream `Compute` chains) by any downstream
/// transform starting at `from_idx`.
fn Planner::sort_windows_used_downstream(
  self : Planner,
  stage : StageState,
  sort_win_cids : Map[Int32, Int32],
  transforms : Array[@rq.Transform],
  from_idx : Int32,
) -> Bool {
  if sort_win_cids.is_empty() {
    return false
  }
  let tainted : Map[Int32, Bool] = Map([])
  for wcid, _ in sort_win_cids {
    tainted.set(wcid, true)
  }
  for scid, _ in stage.stage_computes {
    let sc_uses : Map[Int32, Int32] = Map([])
    count_stage_window_uses(stage, self.dialect, scid, sc_uses)
    for wcid, _ in sc_uses {
      if sort_win_cids.contains(wcid) {
        tainted.set(scid, true)
        break
      }
    }
  }
  let expr_hits_tainted = fn(expr : @rq.Expr) -> Bool {
    let refs : Array[Int32] = []
    let seen : Map[Int32, Bool] = Map([])
    collect_expr_cids(expr, refs, seen)
    for cid in refs {
      if tainted.contains(cid) {
        return true
      }
    }
    false
  }
  for ti in from_idx..<transforms.length() {
    match transforms[ti] {
      Compute(comp) => {
        let mut hits = expr_hits_tainted(comp.expr)
        match comp.window {
          Some(win) => {
            if !hits {
              for pcid in win.partition {
                if tainted.contains(pcid) {
                  hits = true
                  break
                }
              }
            }
            if !hits {
              for cs in win.sort {
                if tainted.contains(cs.column) {
                  hits = true
                  break
                }
              }
            }
            if !hits {
              match win.frame {
                Some(wf) => {
                  match wf.start {
                    Some(se) => if expr_hits_tainted(se) { hits = true }
                    None => ()
                  }
                  if !hits {
                    match wf.end {
                      Some(ee) => if expr_hits_tainted(ee) { hits = true }
                      None => ()
                    }
                  }
                }
                None => ()
              }
            }
            if hits {
              return true
            }
          }
          None =>
            if hits {
              tainted.set(comp.id, true)
              if comp.is_aggregation {
                return true
              }
            }
        }
      }
      Filter(pred) => if expr_hits_tainted(pred) { return true }
      Aggregate(part_cids, agg_cids) => {
        for cid in part_cids {
          if tainted.contains(cid) {
            return true
          }
        }
        for cid in agg_cids {
          if tainted.contains(cid) {
            return true
          }
        }
      }
      Join(_, _, cond, _) => if expr_hits_tainted(cond) { return true }
      Sort(next_sorts) =>
        for cs in next_sorts {
          if tainted.contains(cs.column) {
            return true
          }
        }
      Take(next_take) => {
        if !next_take.partition.is_empty() {
          for pcid in next_take.partition {
            if tainted.contains(pcid) {
              return true
            }
          }
          for cs in next_take.sort {
            if tainted.contains(cs.column) {
              return true
            }
          }
        }
        match next_take.range_start {
          Some(se) => if expr_hits_tainted(se) { return true }
          None => ()
        }
        match next_take.range_end {
          Some(ee) => if expr_hits_tainted(ee) { return true }
          None => ()
        }
      }
      Select(scids) =>
        for cid in scids {
          if tainted.contains(cid) {
            return true
          }
        }
      _ => ()
    }
  }
  false
}

///|
fn is_simple_take_projection(expr : @rq.Expr) -> Bool {
  match expr.kind {
    ColumnRef(_) | Literal(_) => true
    Binary(Add | Sub | Mul, left, right) =>
      is_simple_take_projection(left) && is_simple_take_projection(right)
    _ => false
  }
}

///|
/// Return `true` if any transform strictly between a non-NoOp `Take` at `take_idx`
/// and the terminal `Select` will trigger a CTE split that carries `order_by` into
/// the `Take` CTE's `SELECT` list (causing SQLite double window evaluation with `ORDER BY ... LIMIT`).
fn has_downstream_split_after_take(
  transforms : Array[@rq.Transform],
  take_idx : Int32,
  dialect : Dialect,
  span : @syntax.Span,
) -> Bool {
  let last_idx = transforms.length() - 1
  for ti in (take_idx + 1)..<last_idx {
    match transforms[ti] {
      Filter(_) | Sort(_) | Join(_, _, _, _) | Select(_) => return true
      Compute(comp) => if !comp.is_aggregation { return true }
      Take(t) =>
        if t.partition.is_empty() {
          return true
        } else {
          match eval_partition_take_range(t, dialect, span) {
            Ok(NoOp) => ()
            _ => return true
          }
        }
      Aggregate(_, _) => return false
      _ => return true
    }
  }
  false
}

///|
/// Unified SQLite/Generic guard deciding whether sorting by `eff_sorts` while
/// `!stage.window_computes.is_empty()` must split `stage` into a CTE first
/// (before setting `order_by` / `has_take`) to prevent duplicate window evaluation.
fn Planner::window_sort_needs_pre_split(
  self : Planner,
  stage : StageState,
  eff_sorts : Array[@rq.ColumnSort],
  transforms : Array[@rq.Transform],
  after_idx : Int32,
  open_after : Bool,
  is_real_take : Bool,
  take_idx : Int32,
  span : @syntax.Span,
) -> Bool {
  if stage.window_computes.is_empty() || eff_sorts.is_empty() {
    return false
  }
  let sort_uses : Map[Int32, Int32] = Map([])
  for cs in eff_sorts {
    count_stage_window_uses(stage, self.dialect, cs.column, sort_uses)
  }
  if sort_uses.is_empty() {
    return false
  }
  if open_after || !stage.joins.is_empty() {
    return true
  }
  for _, cnt in sort_uses {
    if cnt >= 2 {
      return true
    }
  }
  if self.dialect == Sqlite {
    if self.sort_windows_used_downstream(
        stage, sort_uses, transforms, after_idx,
      ) {
      return true
    }
    if is_real_take &&
      has_downstream_split_after_take(transforms, take_idx, self.dialect, span) {
      return true
    }
  } else if is_real_take {
    for ti in after_idx..<transforms.length() {
      match transforms[ti] {
        Select(scids) => {
          let win_uses : Map[Int32, Int32] = Map([])
          let direct_proj : Map[Int32, Bool] = Map([])
          for scid in scids {
            direct_proj.set(scid, true)
            count_stage_window_uses(stage, self.dialect, scid, win_uses)
          }
          for cs in eff_sorts {
            if !direct_proj.contains(cs.column) {
              count_stage_window_uses(stage, self.dialect, cs.column, win_uses)
            }
          }
          for wcid, _ in sort_uses {
            if win_uses.get(wcid).unwrap_or(0) >= 2 {
              return true
            }
          }
          break
        }
        _ => ()
      }
    }
  }
  false
}

///|
/// Check whether `expr` reuses any window computation in `stage` such that inlining it
/// in the same SQL stage would duplicate an `OVER (...)` evaluation:
/// - references a named `window_compute` (`w.name is Some(_)`), OR
/// - references a `stage_compute` that itself depends on a window, OR
/// - references an anonymous `window_compute` that is already referenced by a prior
///   `stage_compute` or appears `>= 2` times inside `expr`.
fn Planner::expr_reuses_window_compute(
  self : Planner,
  expr : @rq.Expr,
  stage : StageState,
) -> Bool {
  let _ = self
  if stage.window_computes.is_empty() {
    return false
  }
  let prior_refs : Map[Int32, Bool] = Map([])
  for _, sc in stage.stage_computes {
    let sc_refs : Array[Int32] = []
    let sc_seen : Map[Int32, Bool] = Map([])
    collect_expr_cids(sc.expr, sc_refs, sc_seen)
    for rcid in sc_refs {
      prior_refs.set(rcid, true)
    }
  }
  let counts : Map[Int32, Int32] = Map([])
  count_expr_cid_refs(expr, self.dialect, counts)
  for cid, cnt in counts {
    match stage.window_computes.get(cid) {
      Some(w) =>
        if w.name is Some(_) || cnt >= 2 || prior_refs.contains(cid) {
          return true
        }
      None =>
        if stage.stage_computes.contains(cid) && depends_on_window(stage, cid) {
          return true
        }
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
/// Cycle-safe check whether `cid` (a `TableColumn` or `SetOp`-origin materialized column)
/// belongs to the wildcard lineage rooted at `wc_cid` (`TableWildcard` or `SetOp` wildcard).
fn Planner::cid_matches_setop_wildcard(
  self : Planner,
  stage : StageState,
  cid : Int32,
  wc_cid : Int32,
) -> Bool {
  self.cid_matches_setop_wildcard_inner(stage, cid, wc_cid, Map([]))
}

///|
fn Planner::cid_matches_setop_wildcard_inner(
  self : Planner,
  stage : StageState,
  cid : Int32,
  wc_cid : Int32,
  visited : Map[Int32, Bool],
) -> Bool {
  if visited.contains(cid) {
    return false
  }
  match (self.query.column_meta(cid), self.query.column_meta(wc_cid)) {
    (Some(cmeta), Some(wmeta)) =>
      match (cmeta.origin, wmeta.origin) {
        (TableColumn(_, tid1, _), TableWildcard(_, tid2)) =>
          tid1 == tid2 ||
          resolve_inlined_tref_id(tid1, stage.inlined_tref_map) ==
          resolve_inlined_tref_id(tid2, stage.inlined_tref_map)
        (TableColumn(_, tid1, _), SetOp(_, _, _) | LoopCol(_, _)) => {
          let resolved_tid1 = resolve_inlined_tref_id(
            tid1,
            stage.inlined_tref_map,
          )
          match stage.inlined_setop_trefs.get(wc_cid) {
            Some(outer_tids) => {
              let mut matched = false
              for otid in outer_tids {
                if tid1 == otid ||
                  resolved_tid1 ==
                  resolve_inlined_tref_id(otid, stage.inlined_tref_map) {
                  matched = true
                  break
                }
              }
              matched
            }
            None => false
          }
        }
        (SetOp(k1, l1, r1), SetOp(k2, l2, r2)) =>
          if k1 != k2 {
            false
          } else {
            visited.set(cid, true)
            let ok = self.cid_matches_setop_wildcard_inner(
                stage, l1, l2, visited,
              ) &&
              self.cid_matches_setop_wildcard_inner(stage, r1, r2, visited)
            visited.remove(cid)
            ok
          }
        (LoopCol(i1, s1), LoopCol(i2, s2)) => {
          visited.set(cid, true)
          let ok = self.cid_matches_setop_wildcard_inner(stage, i1, i2, visited) &&
            self.cid_matches_setop_wildcard_inner(stage, s1, s2, visited)
          visited.remove(cid)
          ok
        }
        _ => false
      }
    _ => false
  }
}

///|
/// Resolve affinity provenance for a wildcard-materialized column `col_name` on `decl`.
fn Planner::decl_wildcard_col_affinity(
  self : Planner,
  decl : @rq.TableDecl,
  col_name : String,
) -> SqliteAffinityProv {
  let _ = self
  match decl.relation.kind {
    ExternRef(parts) =>
      ExternCol(extern_table_path_key(parts), ascii_to_lower(col_name))
    Literal(_, _) => KnownNone
    _ => Unknown
  }
}

///|
/// Resolve a `cid` into a `SourceColInfo` if it comes from `stage`'s `FROM`/`JOIN` sources
/// (including wildcard-origin columns belonging to `stage.active_tref_quals` via `inlined_tref_map`
/// and post-`SetOp` wildcard-materialized columns belonging to `stage.setop_wc_owners`).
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
            TableColumn(table_id, tref_id, col_name) if !col_name.is_empty() => {
              let resolved_tid = resolve_inlined_tref_id(
                tref_id,
                stage.inlined_tref_map,
              )
              match stage.active_tref_quals.get(resolved_tid) {
                Some(qual) => {
                  let aff : SqliteAffinityProv = match
                    self.query.table_decl(table_id) {
                    Some(decl) =>
                      self.decl_wildcard_col_affinity(decl, col_name)
                    None => Unknown
                  }
                  Some({
                    phys_name: col_name,
                    table_qualifier: qual,
                    skip_when_wildcard_selected: false,
                    owner_tref_id: Some(resolved_tid),
                    lost_affinity: false,
                    affinity_prov: aff,
                    collation_prov: HasCollation,
                  })
                }
                None => None
              }
            }
            SetOp(_, _, _) =>
              match meta.name {
                Some(col_name) if !col_name.is_empty() &&
                  !stage.setop_wc_owners.is_empty() => {
                  for wc_cid, synth_tid in stage.setop_wc_owners {
                    if self.cid_matches_setop_wildcard(stage, cid, wc_cid) {
                      match stage.active_tref_quals.get(synth_tid) {
                        Some(qual) =>
                          return Some({
                            phys_name: col_name,
                            table_qualifier: qual,
                            skip_when_wildcard_selected: false,
                            owner_tref_id: Some(synth_tid),
                            lost_affinity: false,
                            affinity_prov: Unknown,
                            collation_prov: HasCollation,
                          })
                        None => ()
                      }
                    }
                  }
                  None
                }
                _ => None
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
  context~ : ExprContext = Scalar,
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
  // (resolved through `inlined_tref_map`) and any `SetOp`-origin column owned by `setop_wc_owners`
  // so deeply nested inlined expressions find their source columns.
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
          SetOp(_, _, _) if !stage.setop_wc_owners.is_empty() =>
            match meta.name {
              Some(col_name) if !col_name.is_empty() =>
                for wc_cid, synth_tid in stage.setop_wc_owners {
                  if self.cid_matches_setop_wildcard(stage, meta.id, wc_cid) {
                    match stage.active_tref_quals.get(synth_tid) {
                      Some(qual) => {
                        bindings.set(meta.id, Source(col_name, qual))
                        break
                      }
                      None => ()
                    }
                  }
                }
              _ => ()
            }
          _ => ()
        }
      }
    }
  }
  {
    query: self.query,
    dialect: self.dialect,
    policy: self.policy,
    bindings,
    qualify_source_cols,
    allow_aggregates,
    allow_windows,
    order_by_aliases,
    order_by_has_wildcard,
    expanding_cids: [],
    known_float_cids: self.known_float_cids,
    sstring_source_cids: self.sstring_source_cids,
    non_numeric_cids: self.non_numeric_cids,
    case_depth: 0,
    context,
    validate_only: false,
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
/// Compute the closed CTE projection list and any deferred window-dependent scalar
/// `stage_computes` for a closed CTE split projecting `target_cids`.
/// When any window in `stage.window_computes` is evaluated `>= 2` times across
/// `target_cids` (directly or transitively via `stage.stage_computes`), materialize
/// the underlying window computes + non-window leaves once into the CTE and defer
/// window-dependent `stage_computes` to the outer stage so every `OVER (...)` runs once.
fn compute_closed_cte_window_split(
  stage : StageState,
  dialect : Dialect,
  target_cids : Array[Int32],
) -> (Array[Int32], Map[Int32, @rq.Compute]) {
  let mut has_shared_window = false
  if !stage.window_computes.is_empty() {
    let win_uses : Map[Int32, Int32] = Map([])
    for cid in target_cids {
      count_stage_window_uses(stage, dialect, cid, win_uses)
    }
    for _, cnt in win_uses {
      if cnt >= 2 {
        has_shared_window = true
        break
      }
    }
  }
  let cte_proj_cids : Array[Int32] = []
  let next_deferred_computes : Map[Int32, @rq.Compute] = Map([])
  if has_shared_window {
    let proj_seen : Map[Int32, Bool] = Map([])
    let defer_visited : Map[Int32, Bool] = Map([])
    let worklist : Array[Int32] = []
    for cid in target_cids {
      worklist.push(cid)
    }
    // Walk in left-to-right order by using index cursor.
    let mut cursor : Int32 = 0
    while cursor < worklist.length() {
      let cid = worklist[cursor]
      cursor += 1
      if stage.stage_computes.contains(cid) &&
        !stage.window_computes.contains(cid) &&
        depends_on_window(stage, cid) {
        if !defer_visited.contains(cid) {
          defer_visited.set(cid, true)
          let comp = stage.stage_computes.get(cid).unwrap()
          next_deferred_computes.set(cid, comp)
          let refs : Array[Int32] = []
          let rseen : Map[Int32, Bool] = Map([])
          collect_expr_cids(comp.expr, refs, rseen)
          for rcid in refs {
            worklist.push(rcid)
          }
        }
      } else if !proj_seen.contains(cid) {
        proj_seen.set(cid, true)
        cte_proj_cids.push(cid)
      }
    }
  } else {
    for cid in target_cids {
      cte_proj_cids.push(cid)
    }
  }
  (cte_proj_cids, next_deferred_computes)
}

///|
/// Reject hand-crafted open-wildcard `Select` transforms that duplicate a wildcard
/// or duplicate a live window-dependent `cid` alongside a wildcard.
fn Planner::check_open_select_no_dup_window_or_wc(
  self : Planner,
  stage : StageState,
  transforms : Array[@rq.Transform],
  from_idx : Int32,
  span : @syntax.Span,
) -> Result[Unit, SqlError] {
  for i in from_idx..<transforms.length() {
    match transforms[i] {
      Select(scids) => {
        let mut wc_cnt : Int32 = 0
        let seen_win : Map[Int32, Bool] = Map([])
        for cid in scids {
          if self.is_wildcard_cid(cid) {
            wc_cnt += 1
            if wc_cnt >= 2 {
              return Err(
                SqlError::new(
                  UnsupportedFeature,
                  "cannot split a CTE projecting multiple table wildcards (`t1.*, t2.*`)",
                  span,
                  hint="close the schema with an explicit `select { ... }`",
                ),
              )
            }
          } else if depends_on_window(stage, cid) {
            if seen_win.contains(cid) {
              return Err(
                SqlError::new(
                  UnsupportedFeature,
                  "cannot split an open-wildcard CTE with duplicate window column cid \{cid} in `Select`",
                  span,
                  hint="close the schema with an explicit `select { ... }`",
                ),
              )
            }
            seen_win.set(cid, true)
          }
        }
        break
      }
      SetOp(_, _, _, _) => break
      _ => ()
    }
  }
  Ok(())
}

///|
/// Finalize the current `StageState` as a CTE `table_k` before transform `split_idx`,
/// and return the fresh outer `StageState` reading `FROM table_k`.
/// - When `open_downstream` is `false` (CLOSED): projects ONLY `live_cids` (no `*`, zero shadowing!).
/// - When `open_downstream` is `true` (OPEN `*`):
///   - Without live window computations: projects ONLY the single live wildcard
///     inside the CTE and defers `stage_computes` to the outer stage!
///   - With live window computations (Case C): projects the single live wildcard plus
///     required live computes inside the CTE (downgrading base-column collisions and
///     non-final columns to `_expr_k`) and skips duplicate outer projection under `SELECT *`.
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
    let mut has_live_window = false
    if !stage.window_computes.is_empty() {
      for cid in live_cids {
        if !self.is_wildcard_cid(cid) && depends_on_window(stage, cid) {
          has_live_window = true
          break
        }
      }
    }
    if has_live_window {
      match
        self.check_open_select_no_dup_window_or_wc(
          stage, transforms, split_idx, span,
        ) {
        Ok(_) => ()
        Err(e) => return Err(e)
      }
      // Build open-CTE projection targets in `live_cids` order: the single wildcard
      // plus all live window/stage computes (preserving column order, e.g. `g6`, `win_reorder`).
      let open_targets : Array[Int32] = []
      let target_seen : Map[Int32, Bool] = Map([])
      let mut saw_wc = false
      for cid in live_cids {
        if cid == wc_cid {
          if !saw_wc {
            saw_wc = true
            target_seen.set(wc_cid, true)
            open_targets.push(wc_cid)
          }
        } else if stage.window_computes.contains(cid) ||
          stage.stage_computes.contains(cid) {
          if !target_seen.contains(cid) {
            target_seen.set(cid, true)
            open_targets.push(cid)
          }
        }
      }
      if !saw_wc {
        open_targets.insert(0, wc_cid)
      }
      let (raw_proj_cids, deferred_win_computes) = compute_closed_cte_window_split(
        stage,
        self.dialect,
        open_targets,
      )
      // Keep only `wc_cid` and materialized computes (never duplicate plain `TableColumn`s
      // already covered by `*` when shared-window splitting unwinds compute dependencies).
      let cte_proj_cids : Array[Int32] = []
      let materialized_cids : Map[Int32, Bool] = Map([])
      for cid in raw_proj_cids {
        if cid == wc_cid {
          cte_proj_cids.push(wc_cid)
        } else if stage.window_computes.contains(cid) ||
          stage.stage_computes.contains(cid) {
          if !materialized_cids.contains(cid) {
            materialized_cids.set(cid, true)
            cte_proj_cids.push(cid)
          }
        }
      }
      match
        self.check_open_multi_table_split_safe(
          stage, live_cids, wc_cid, wc_tref_id, materialized_cids, span,
        ) {
        Ok(_) => ()
        Err(e) => return Err(e)
      }
      let cte_name = match self.alloc_cte_name(span) {
        Ok(n) => n
        Err(e) => return Err(e)
      }
      let q_cte = match self.quote_ident(cte_name, span) {
        Ok(q) => q
        Err(e) => return Err(e)
      }
      // Always isolate every projected compute in an open-`*` CTE with `_expr_k`
      // (`force_alias_extra_singles = true`) so unreferenced same-name base-table
      // columns can never silently shadow outer `WHERE`/`ORDER BY`/`derive` bindings.
      let (cte_select, pos_cols, _) = match
        self.render_stage_select(
          stage,
          cte_proj_cids,
          stage.has_take,
          true,
          true,
          false,
          None,
          span,
        ) {
        Ok(triple) => triple
        Err(e) => return Err(e)
      }
      let was_mat = self.cte_needs_sqlite_materialized(
        stage, cte_proj_cids, span,
      )
      match self.push_cte(cte_name, Select(cte_select), was_mat, span) {
        Ok(_) => ()
        Err(e) => return Err(e)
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
      for idx in 0..<cte_proj_cids.length() {
        let cid = cte_proj_cids[idx]
        if cid == wc_cid {
          continue
        }
        match pos_cols[idx] {
          Some(pcol) => {
            let skip_wc = match self.query.column_meta(cid) {
              Some(meta) =>
                match meta.name {
                  Some(n) if !n.is_empty() => n == pcol.phys_name
                  _ => true
                }
              None => true
            }
            next_source_cols.set(cid, {
              phys_name: pcol.phys_name,
              table_qualifier: q_cte,
              skip_when_wildcard_selected: skip_wc,
              owner_tref_id: Some(wc_tref_id),
              lost_affinity: pcol.lost_affinity,
              affinity_prov: pcol.affinity_prov,
              collation_prov: pcol.collation_prov,
            })
          }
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
      let next_setop_wcs : Map[Int32, Int32] = Map([])
      if stage.joins.is_empty() {
        for cid, tid in stage.wildcard_cids {
          next_wcs.set(cid, tid)
        }
        for cid, tid in stage.setop_wc_owners {
          next_setop_wcs.set(cid, tid)
        }
      } else {
        next_wcs.set(wc_cid, wc_tref_id)
        match stage.setop_wc_owners.get(wc_cid) {
          Some(tid) => next_setop_wcs.set(wc_cid, tid)
          None => ()
        }
      }
      let next_computes : Map[Int32, @rq.Compute] = Map([])
      for cid, comp in deferred_win_computes {
        next_computes.set(cid, comp)
      }
      for cid, comp in stage.stage_computes {
        if !materialized_cids.contains(cid) &&
          !next_computes.contains(cid) &&
          !depends_on_window(stage, cid) {
          next_computes.set(cid, comp)
        }
      }
      let next_wc_extra : Map[Int32, Bool] = Map([])
      if stage.joins.is_empty() {
        for tid, v in stage.wildcard_has_extra_cols {
          next_wc_extra.set(tid, v)
        }
      } else if stage.wildcard_has_extra_cols.contains(wc_tref_id) {
        next_wc_extra.set(wc_tref_id, true)
      }
      if cte_proj_cids.length() > 1 {
        next_wc_extra.set(wc_tref_id, true)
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
          carried_sort,
          setop_wc_owners=next_setop_wcs,
          inlined_setop_trefs=stage.inlined_setop_trefs,
          unmat_sstring_source=classify_stage_cte_unmat_sstring(
            stage, cte_proj_cids, was_mat, span,
          ),
          wildcard_has_extra_cols=next_wc_extra,
        ),
      )
    }
    // On multi-table stages, transitively verify no non-materialized live column or deferred
    // compute chain depends on a joined table other than `wc_tref_id`.
    match
      self.check_open_multi_table_split_safe(
        stage,
        live_cids,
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
    let q_cte = match self.quote_ident(cte_name, span) {
      Ok(q) => q
      Err(e) => return Err(e)
    }
    let (cte_select, _, _) = match
      self.render_stage_select(
        stage,
        [wc_cid],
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
    let was_mat = self.cte_needs_sqlite_materialized(stage, [wc_cid], span)
    match self.push_cte(cte_name, Select(cte_select), was_mat, span) {
      Ok(_) => ()
      Err(e) => return Err(e)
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
    let next_setop_wcs : Map[Int32, Int32] = Map([])
    if stage.joins.is_empty() {
      for cid, tid in stage.wildcard_cids {
        next_wcs.set(cid, tid)
      }
      for cid, tid in stage.setop_wc_owners {
        next_setop_wcs.set(cid, tid)
      }
    } else {
      next_wcs.set(wc_cid, wc_tref_id)
      match stage.setop_wc_owners.get(wc_cid) {
        Some(tid) => next_setop_wcs.set(wc_cid, tid)
        None => ()
      }
    }
    let next_computes : Map[Int32, @rq.Compute] = Map([])
    for cid, comp in stage.stage_computes {
      if !depends_on_window(stage, cid) {
        next_computes.set(cid, comp)
      }
    }
    let next_wc_extra : Map[Int32, Bool] = Map([])
    if stage.joins.is_empty() {
      for tid, v in stage.wildcard_has_extra_cols {
        next_wc_extra.set(tid, v)
      }
    } else if stage.wildcard_has_extra_cols.contains(wc_tref_id) {
      next_wc_extra.set(wc_tref_id, true)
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
        carried_sort,
        setop_wc_owners=next_setop_wcs,
        inlined_setop_trefs=stage.inlined_setop_trefs,
        unmat_sstring_source=classify_stage_cte_unmat_sstring(
          stage,
          [wc_cid],
          was_mat,
          span,
        ),
        wildcard_has_extra_cols=next_wc_extra,
      ),
    )
  }
  // Closed split: `live_cids` may be empty (e.g. `take 5 | aggregate { count this }`),
  // in which case `render_stage_select` emits a dummy `1 AS _expr_k` (or `COUNT(*) AS _expr_k`).
  let (cte_proj_cids, next_deferred_computes) = compute_closed_cte_window_split(
    stage,
    self.dialect,
    live_cids,
  )
  let cte_name = match self.alloc_cte_name(span) {
    Ok(n) => n
    Err(e) => return Err(e)
  }
  let q_cte = match self.quote_ident(cte_name, span) {
    Ok(q) => q
    Err(e) => return Err(e)
  }
  let (cte_select, pos_cols, _) = match
    self.render_stage_select(
      stage,
      cte_proj_cids,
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
  let was_mat = self.cte_needs_sqlite_materialized(stage, cte_proj_cids, span)
  match self.push_cte(cte_name, Select(cte_select), was_mat, span) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let next_source_cols : Map[Int32, SourceColInfo] = Map([])
  for i in 0..<cte_proj_cids.length() {
    let cid = cte_proj_cids[i]
    match pos_cols[i] {
      Some(pcol) =>
        next_source_cols.set(cid, {
          phys_name: pcol.phys_name,
          table_qualifier: q_cte,
          skip_when_wildcard_selected: false,
          owner_tref_id: None,
          lost_affinity: pcol.lost_affinity,
          affinity_prov: pcol.affinity_prov,
          collation_prov: pcol.collation_prov,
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
      next_deferred_computes,
      carried_sort,
      inlined_setop_trefs=stage.inlined_setop_trefs,
      unmat_sstring_source=classify_stage_cte_unmat_sstring(
        stage, cte_proj_cids, was_mat, span,
      ),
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
    if stage.has_take ||
      !stage.window_computes.is_empty() ||
      !stage.distinct_on.is_empty() ||
      !stage.qualifies.is_empty() {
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
    let q_cte = match self.quote_ident(cte_name, span) {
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
    let was_mat = self.cte_needs_sqlite_materialized(stage, [wc_cid], span)
    match self.push_cte(cte_name, Select(cte_select), was_mat, span) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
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
    let next_setop_wcs : Map[Int32, Int32] = Map([])
    if stage.joins.is_empty() {
      for cid, tid in stage.wildcard_cids {
        next_wcs.set(cid, tid)
      }
      for cid, tid in stage.setop_wc_owners {
        next_setop_wcs.set(cid, tid)
      }
    } else {
      next_wcs.set(wc_cid, wc_tref_id)
      match stage.setop_wc_owners.get(wc_cid) {
        Some(tid) => next_setop_wcs.set(wc_cid, tid)
        None => ()
      }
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
        setop_wc_owners=next_setop_wcs,
        inlined_setop_trefs=stage.inlined_setop_trefs,
        unmat_sstring_source=classify_stage_cte_unmat_sstring(
          stage,
          [wc_cid],
          was_mat,
          span,
        ),
      ),
    )
  }
  if mid_has_wc && !open_after {
    // Open intermediate Select followed by a CLOSED downstream consumer:
    // never emit `SELECT *, ... AS _expr_0` (which collides with an unreferenced base
    // column named `_expr_0` on SQLite); instead verify every downstream live cid is
    // exposed by `mid_cids` (directly or via `wc_tref_id`) and emit a closed CTE
    // projecting ONLY the concrete downstream live cids.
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
    let allowed_mid : Map[Int32, Bool] = Map([])
    for cid in mid_cids {
      allowed_mid.set(cid, true)
    }
    for cs in stage.order_by {
      allowed_mid.set(cs.column, true)
    }
    let live_after = self.collect_live_cids(
      transforms,
      sel_idx + 1,
      stage.order_by,
    )
    for lcid in live_after {
      if allowed_mid.contains(lcid) {
        continue
      }
      let covered_by_wc = match self.lookup_stage_source_col(stage, lcid) {
        Some(info) =>
          match info.owner_tref_id {
            Some(tid) =>
              resolve_inlined_tref_id(tid, stage.inlined_tref_map) == wc_tref_id
            None => false
          }
        None =>
          match self.query.column_meta(lcid) {
            Some(meta) =>
              match meta.origin {
                TableColumn(_, tid, _) =>
                  resolve_inlined_tref_id(tid, stage.inlined_tref_map) ==
                  wc_tref_id
                _ => false
              }
            None => false
          }
      }
      if !covered_by_wc {
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "cannot narrow an open intermediate `Select` to a closed CTE because downstream references column cid \{lcid} outside the projected schema",
            span,
            hint="close the schema with an explicit `select { ... }`",
          ),
        )
      }
    }
    return self.split_stage_into_cte(
      stage,
      transforms,
      sel_idx + 1,
      false,
      true,
      span,
    )
  }
  // Closed intermediate Select (`mid_has_wc == false`):
  // project `mid_cids` plus any carried sort cids not already included, splitting out
  // shared anonymous windows via `compute_closed_cte_window_split` so every `OVER (...)` runs once.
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
  let (cte_proj_cids, next_deferred_computes) = compute_closed_cte_window_split(
    stage,
    self.dialect,
    proj_cids,
  )
  let cte_name = match self.alloc_cte_name(span) {
    Ok(n) => n
    Err(e) => return Err(e)
  }
  let q_cte = match self.quote_ident(cte_name, span) {
    Ok(q) => q
    Err(e) => return Err(e)
  }
  let (cte_select, pos_cols, _) = match
    self.render_stage_select(
      stage,
      cte_proj_cids,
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
  let was_mat = self.cte_needs_sqlite_materialized(stage, cte_proj_cids, span)
  match self.push_cte(cte_name, Select(cte_select), was_mat, span) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let next_source_cols : Map[Int32, SourceColInfo] = Map([])
  for i in 0..<cte_proj_cids.length() {
    let cid = cte_proj_cids[i]
    match pos_cols[i] {
      Some(pcol) =>
        next_source_cols.set(cid, {
          phys_name: pcol.phys_name,
          table_qualifier: q_cte,
          skip_when_wildcard_selected: false,
          owner_tref_id: None,
          lost_affinity: pcol.lost_affinity,
          affinity_prov: pcol.affinity_prov,
          collation_prov: pcol.collation_prov,
        })
      None => ()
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
      next_deferred_computes,
      stage.order_by.copy(),
      inlined_setop_trefs=stage.inlined_setop_trefs,
      unmat_sstring_source=classify_stage_cte_unmat_sstring(
        stage, cte_proj_cids, was_mat, span,
      ),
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

///|
/// Dialect-weighted occurrence counter for source-column references reachable from `expr`
/// after expanding in-stage computes (cycle-safe), matching `count_expr_cid_refs_weighted`
/// (e.g. SQLite dynamic `std.text.ends_with` 3x expansion) and also reporting whether any
/// raw `SString` appears in `expr` or its inlined computes.
fn count_stage_source_refs_in_expr(
  stage : StageState,
  dialect : Dialect,
  expr : @rq.Expr,
  weight : Int32,
  counts : Map[Int32, Int32],
  visiting : Map[Int32, Bool],
) -> Bool {
  if weight <= 0 {
    return false
  }
  match expr.kind {
    ColumnRef(cid) => {
      if visiting.contains(cid) {
        return false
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
          visiting.set(cid, true)
          let mut has_ss = count_stage_source_refs_in_expr(
            stage,
            dialect,
            comp.expr,
            weight,
            counts,
            visiting,
          )
          match comp.window {
            Some(win) => {
              for pcid in win.partition {
                if count_stage_source_refs_in_expr(
                    stage,
                    dialect,
                    { kind: ColumnRef(pcid), span: comp.span, },
                    weight,
                    counts,
                    visiting,
                  ) {
                  has_ss = true
                }
              }
              for cs in win.sort {
                if count_stage_source_refs_in_expr(
                    stage,
                    dialect,
                    { kind: ColumnRef(cs.column), span: comp.span, },
                    weight,
                    counts,
                    visiting,
                  ) {
                  has_ss = true
                }
              }
            }
            None => ()
          }
          visiting.remove(cid)
          has_ss
        }
        None => {
          let prev = match counts.get(cid) {
            Some(v) => v
            None => 0
          }
          counts.set(cid, sat_add_pos(prev, weight))
          false
        }
      }
    }
    SString(parts) => {
      for p in parts {
        match p {
          Expr(e, _) => {
            let _ = count_stage_source_refs_in_expr(
              stage, dialect, e, weight, counts, visiting,
            )
          }
          Literal(_) => ()
        }
      }
      true
    }
    Unary(Not, inner) => {
      let eff_w = if dialect_lacks_bool_expr(dialect) {
        sat_mul_pos(weight, 2)
      } else {
        weight
      }
      count_stage_source_refs_in_expr(
        stage, dialect, inner, eff_w, counts, visiting,
      )
    }
    Unary(_, inner) | Cast(inner, _) =>
      count_stage_source_refs_in_expr(
        stage, dialect, inner, weight, counts, visiting,
      )
    Binary(op, l, r) =>
      match op {
        DivInt if dialect == Ansi => {
          let w3 = sat_mul_pos(weight, 3)
          let a = count_stage_source_refs_in_expr(
            stage, dialect, l, w3, counts, visiting,
          )
          let b = count_stage_source_refs_in_expr(
            stage, dialect, r, w3, counts, visiting,
          )
          a || b
        }
        RegexSearch if dialect == Snowflake =>
          match r.kind {
            Literal(String(_)) | Literal(RawString(_)) =>
              count_stage_source_refs_in_expr(
                stage, dialect, l, weight, counts, visiting,
              )
            _ => {
              let a = count_stage_source_refs_in_expr(
                stage,
                dialect,
                l,
                sat_mul_pos(weight, 2),
                counts,
                visiting,
              )
              let b = count_stage_source_refs_in_expr(
                stage,
                dialect,
                r,
                sat_mul_pos(weight, 3),
                counts,
                visiting,
              )
              a || b
            }
          }
        _ => {
          let a = count_stage_source_refs_in_expr(
            stage, dialect, l, weight, counts, visiting,
          )
          let b = count_stage_source_refs_in_expr(
            stage, dialect, r, weight, counts, visiting,
          )
          a || b
        }
      }
    BuiltinCall(name, args) =>
      match (name, dialect, args) {
        ("std.any" | "std.every", Mssql | Oracle, [x]) =>
          count_stage_source_refs_in_expr(
            stage,
            dialect,
            x,
            sat_mul_pos(weight, 2),
            counts,
            visiting,
          )
        ("std.regex", Snowflake, [text, pat]) =>
          match pat.kind {
            Literal(String(_)) | Literal(RawString(_)) =>
              count_stage_source_refs_in_expr(
                stage, dialect, text, weight, counts, visiting,
              )
            _ => {
              let a = count_stage_source_refs_in_expr(
                stage,
                dialect,
                text,
                sat_mul_pos(weight, 2),
                counts,
                visiting,
              )
              let b = count_stage_source_refs_in_expr(
                stage,
                dialect,
                pat,
                sat_mul_pos(weight, 3),
                counts,
                visiting,
              )
              a || b
            }
          }
        ("std.text.contains", Mssql, [sub, col]) =>
          match sub.kind {
            Literal(String(_)) | Literal(RawString(_)) =>
              count_stage_source_refs_in_expr(
                stage, dialect, col, weight, counts, visiting,
              )
            _ => {
              let a = count_stage_source_refs_in_expr(
                stage,
                dialect,
                sub,
                sat_mul_pos(weight, 2),
                counts,
                visiting,
              )
              let b = count_stage_source_refs_in_expr(
                stage,
                dialect,
                col,
                sat_mul_pos(weight, 2),
                counts,
                visiting,
              )
              a || b
            }
          }
        (
          "std.text.starts_with",
          Generic
          | Ansi
          | Mysql
          | Mssql
          | Oracle
          | Redshift,
          [prefix, col],
        ) => {
          let a = count_stage_source_refs_in_expr(
            stage,
            dialect,
            prefix,
            sat_mul_pos(weight, 2),
            counts,
            visiting,
          )
          let b = count_stage_source_refs_in_expr(
            stage, dialect, col, weight, counts, visiting,
          )
          a || b
        }
        (
          "std.text.starts_with",
          Sqlite
          | Postgres
          | Duckdb
          | Clickhouse
          | Bigquery
          | Snowflake
          | Glaredb,
          [prefix, col],
        ) => {
          let a = count_stage_source_refs_in_expr(
            stage, dialect, prefix, weight, counts, visiting,
          )
          let b = count_stage_source_refs_in_expr(
            stage, dialect, col, weight, counts, visiting,
          )
          a || b
        }
        ("std.text.ends_with", Generic | Ansi | Oracle, [suffix, col]) => {
          let a = count_stage_source_refs_in_expr(
            stage,
            dialect,
            suffix,
            sat_mul_pos(weight, 4),
            counts,
            visiting,
          )
          let b = count_stage_source_refs_in_expr(
            stage,
            dialect,
            col,
            sat_mul_pos(weight, 3),
            counts,
            visiting,
          )
          a || b
        }
        (
          "std.text.ends_with",
          Postgres
          | Mysql
          | Mssql
          | Redshift
          | Glaredb,
          [suffix, col],
        ) => {
          let a = count_stage_source_refs_in_expr(
            stage,
            dialect,
            suffix,
            sat_mul_pos(weight, 2),
            counts,
            visiting,
          )
          let b = count_stage_source_refs_in_expr(
            stage, dialect, col, weight, counts, visiting,
          )
          a || b
        }
        (
          "std.text.ends_with",
          Duckdb
          | Clickhouse
          | Bigquery
          | Snowflake,
          [suffix, col],
        ) => {
          let a = count_stage_source_refs_in_expr(
            stage, dialect, suffix, weight, counts, visiting,
          )
          let b = count_stage_source_refs_in_expr(
            stage, dialect, col, weight, counts, visiting,
          )
          a || b
        }
        ("std.text.ends_with", Sqlite, [suffix, col]) =>
          match suffix.kind {
            Literal(String(_)) | Literal(RawString(_)) =>
              count_stage_source_refs_in_expr(
                stage, dialect, col, weight, counts, visiting,
              )
            _ => {
              let a = count_stage_source_refs_in_expr(
                stage,
                dialect,
                suffix,
                sat_mul_pos(weight, 3),
                counts,
                visiting,
              )
              let b = count_stage_source_refs_in_expr(
                stage,
                dialect,
                col,
                sat_mul_pos(weight, 3),
                counts,
                visiting,
              )
              a || b
            }
          }
        _ => {
          let mut any_ss = false
          for a in args {
            if count_stage_source_refs_in_expr(
                stage, dialect, a, weight, counts, visiting,
              ) {
              any_ss = true
            }
          }
          any_ss
        }
      }
    Array(args) => {
      let mut any_ss = false
      for a in args {
        if count_stage_source_refs_in_expr(
            stage, dialect, a, weight, counts, visiting,
          ) {
          any_ss = true
        }
      }
      any_ss
    }
    Case(branches, otherwise) => {
      let mut any_ss = false
      for br in branches {
        let (c, v) = br
        if count_stage_source_refs_in_expr(
            stage, dialect, c, weight, counts, visiting,
          ) {
          any_ss = true
        }
        if count_stage_source_refs_in_expr(
            stage, dialect, v, weight, counts, visiting,
          ) {
          any_ss = true
        }
      }
      match otherwise {
        Some(o) =>
          if count_stage_source_refs_in_expr(
              stage, dialect, o, weight, counts, visiting,
            ) {
            any_ss = true
          }
        None => ()
      }
      any_ss
    }
    FString(parts) => {
      let mut any_ss = false
      for p in parts {
        match p {
          Expr(e, _) =>
            if count_stage_source_refs_in_expr(
                stage, dialect, e, weight, counts, visiting,
              ) {
              any_ss = true
            }
          Literal(_) => ()
        }
      }
      any_ss
    }
    Range(s_opt, e_opt) => {
      let mut any_ss = false
      match s_opt {
        Some(s) =>
          if count_stage_source_refs_in_expr(
              stage, dialect, s, weight, counts, visiting,
            ) {
            any_ss = true
          }
        None => ()
      }
      match e_opt {
        Some(e) =>
          if count_stage_source_refs_in_expr(
              stage, dialect, e, weight, counts, visiting,
            ) {
            any_ss = true
          }
        None => ()
      }
      any_ss
    }
    Literal(_) | Param(_) => false
  }
}

///|
/// Return `true` when `stage` reads from a flattenable unmaterialized SQLite `SString` CTE and
/// references any source column `>= 2` weighted times (across `SELECT`, `WHERE`, `GROUP BY`,
/// `HAVING`, `ORDER BY`, dynamic `ends_with`, or windows), combines `*` with filtering/sorting/
/// extra columns, or embeds raw `SString` expressions that could reference the source column.
fn Planner::stage_needs_unmat_sstring_source_barrier(
  self : Planner,
  stage : StageState,
  select_cids : Array[Int32],
  emit_order_by : Bool,
  span : @syntax.Span,
) -> Bool {
  if self.dialect != Sqlite ||
    stage.unmat_sstring_source != FlattenableUnmatSString ||
    !stage.joins.is_empty() {
    return false
  }
  let counts : Map[Int32, Int32] = Map([])
  let mut has_wc = false
  let mut has_ss = false
  for cid in select_cids {
    if self.is_wildcard_cid(cid) {
      has_wc = true
    } else if count_stage_source_refs_in_expr(
        stage,
        self.dialect,
        { kind: ColumnRef(cid), span, },
        1,
        counts,
        Map([]),
      ) {
      has_ss = true
    }
  }
  for pred in stage.wheres {
    if count_stage_source_refs_in_expr(
        stage,
        self.dialect,
        pred,
        1,
        counts,
        Map([]),
      ) {
      has_ss = true
    }
  }
  for pred in stage.havings {
    if count_stage_source_refs_in_expr(
        stage,
        self.dialect,
        pred,
        1,
        counts,
        Map([]),
      ) {
      has_ss = true
    }
  }
  for gcid in stage.group_by {
    if count_stage_source_refs_in_expr(
        stage,
        self.dialect,
        { kind: ColumnRef(gcid), span, },
        1,
        counts,
        Map([]),
      ) {
      has_ss = true
    }
  }
  if emit_order_by {
    for cs in stage.order_by {
      if count_stage_source_refs_in_expr(
          stage,
          self.dialect,
          { kind: ColumnRef(cs.column), span, },
          1,
          counts,
          Map([]),
        ) {
        has_ss = true
      }
    }
  }
  if has_ss {
    return true
  }
  if has_wc &&
    (
      !stage.wheres.is_empty() ||
      !stage.havings.is_empty() ||
      !stage.group_by.is_empty() ||
      (emit_order_by && !stage.order_by.is_empty()) ||
      select_cids.length() > 1 ||
      !stage.window_computes.is_empty()
    ) {
    return true
  }
  for _, cnt in counts {
    if cnt >= 2 {
      return true
    }
  }
  false
}

///|
/// Emit a branch-local `AS MATERIALIZED (SELECT * FROM <stage.from_sql>)` CTE so SQLite
/// evaluates an upstream unmaterialized `SString` CTE at most once per row without mutating
/// the shared `TableDecl` cache.
fn Planner::pin_unmat_sstring_source(
  self : Planner,
  stage : StageState,
  span : @syntax.Span,
) -> Result[StageState, SqlError] {
  let old_from = stage.from_sql
  let mat_cte = match self.alloc_cte_name(span) {
    Ok(n) => n
    Err(e) => return Err(e)
  }
  let q_mat = match self.quote_ident(mat_cte, span) {
    Ok(q) => q
    Err(e) => return Err(e)
  }
  match
    self.push_cte(
      mat_cte,
      Select({
        distinct_on: [],
        items: [Wildcard],
        from: Some(old_from),
        joins: [],
        wheres: [],
        group_by: [],
        havings: [],
        qualifies: [],
        order_by: [],
        pagination: NoPagination,
      }),
      true,
      span,
    ) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let next_used : Map[String, Bool] = Map([])
  for k_name, v_bool in stage.used_stage_aliases {
    next_used.set(k_name, v_bool)
  }
  next_used.set(ascii_to_lower(mat_cte), true)
  let next_active_quals : Map[Int32, String] = Map([])
  for tid, q in stage.active_tref_quals {
    if q == old_from {
      next_active_quals.set(tid, q_mat)
    } else {
      next_active_quals.set(tid, q)
    }
  }
  let next_src : Map[Int32, SourceColInfo] = Map([])
  for cid, info in stage.source_cols {
    if info.table_qualifier == old_from {
      next_src.set(cid, { ..info, table_qualifier: q_mat, })
    } else {
      next_src.set(cid, info)
    }
  }
  stage.unmat_sstring_source = NoUnmatSString
  Ok({
    ..stage,
    from_sql: q_mat,
    used_stage_aliases: next_used,
    active_tref_quals: next_active_quals,
    source_cols: next_src,
    unmat_sstring_source: NoUnmatSString,
  })
}

///|
fn Planner::maybe_pin_unmat_sstring_source(
  self : Planner,
  stage : StageState,
  select_cids : Array[Int32],
  emit_order_by : Bool,
  span : @syntax.Span,
) -> Result[StageState, SqlError] {
  if self.stage_needs_unmat_sstring_source_barrier(
      stage, select_cids, emit_order_by, span,
    ) {
    self.pin_unmat_sstring_source(stage, span)
  } else {
    Ok(stage)
  }
}

///|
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
  let stage = match
    self.maybe_pin_unmat_sstring_source(stage, select_cids, emit_order_by, span) {
    Ok(s) => s
    Err(e) => return Err(e)
  }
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
  // ClickHouse exposes SELECT aliases globally (including within SELECT and WHERE),
  // so pre-collect output alias names to qualify colliding source columns and prevent CYCLIC_ALIASES.
  let ch_pre_alias_map : Map[String, Array[Int32]]? = if self.dialect ==
    Clickhouse {
    let m : Map[String, Array[Int32]] = Map([])
    let add_ch_alias = fn(name : String, cid : Int32) -> Unit {
      let key = ascii_to_lower(name)
      match m.get(key) {
        Some(arr) => arr.push(cid)
        None => m.set(key, [cid])
      }
    }
    for cid in select_cids {
      if self.is_wildcard_cid(cid) {
        continue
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
        Some(comp) =>
          match comp.name {
            Some(n) if !n.is_empty() => add_ch_alias(n, cid)
            _ => ()
          }
        None =>
          match self.query.column_meta(cid) {
            Some(meta) =>
              match meta.name {
                Some(n) if !n.is_empty() => add_ch_alias(n, cid)
                _ =>
                  match self.lookup_stage_source_col(stage, cid) {
                    Some(info) => add_ch_alias(info.phys_name, cid)
                    None => ()
                  }
              }
            None => ()
          }
      }
    }
    Some(m)
  } else {
    None
  }
  let select_ctx = self.build_stage_expr_ctx(
    stage,
    select_cids,
    ch_pre_alias_map,
    self.dialect == Clickhouse && select_has_wildcard,
    is_multi_table,
    stage.has_aggregate,
    has_windows,
  )
  let items : Array[SqlSelectItem] = []
  let pos_cols : Array[CtePosCol?] = []
  let used_cte_names : Map[String, Bool] = Map([])
  // Collect known base/inherited column names belonging to selected wildcard tref(s)
  // so open-`*` CTEs downgrade colliding derived/window aliases (e.g. `dept = amount`,
  // `amount = sum amount`) to `_expr_k` instead of creating duplicate columns in the CTE.
  let wc_base_col_names : Map[String, Bool] = Map([])
  if is_cte && select_has_wildcard {
    for _, info in stage.source_cols {
      match info.owner_tref_id {
        Some(tid) if selected_wc_trefs.contains(
            resolve_inlined_tref_id(tid, stage.inlined_tref_map),
          ) => wc_base_col_names.set(ascii_to_lower(info.phys_name), true)
        _ => ()
      }
    }
    for meta in self.query.columns {
      match meta.origin {
        TableColumn(_, tref_id, col_name) if !col_name.is_empty() &&
          selected_wc_trefs.contains(
            resolve_inlined_tref_id(tref_id, stage.inlined_tref_map),
          ) => wc_base_col_names.set(ascii_to_lower(col_name), true)
        SetOp(_, _, _) if !stage.setop_wc_owners.is_empty() =>
          match meta.name {
            Some(col_name) if !col_name.is_empty() =>
              for wc_cid, synth_tid in stage.setop_wc_owners {
                if selected_wc_trefs.contains(synth_tid) &&
                  self.cid_matches_setop_wildcard(stage, meta.id, wc_cid) {
                  wc_base_col_names.set(ascii_to_lower(col_name), true)
                  break
                }
              }
            _ => ()
          }
        _ => ()
      }
    }
  }
  // Pre-collect all real column names referenced in `query.columns` (case-insensitive)
  // so synthesized internal aliases (`_expr_N` / `_mp_expr_N`) never collide with existing
  // base-table columns or explicit output aliases in either CTE or final SELECT stages.
  let reserved_internal_names = self.collect_reserved_internal_names()
  let alloc_cte_internal = fn() -> String {
    if is_cte && select_has_wildcard {
      self.alloc_open_cte_col_name(used_cte_names, reserved_internal_names)
    } else {
      self.alloc_internal_col_name(used_cte_names, reserved_internal_names)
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
    let q_guard = match self.quote_ident(guard_name, span) {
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
          // Oracle forbids unqualified `*` when combined with any additional projected item.
          if is_multi_table ||
            (
              self.dialect == Oracle &&
              (select_cids.length() > 1 || extra_rank_proj is Some(_))
            ) {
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
            Some(alloc_cte_internal())
          } else {
            match comp.name {
              Some(n) if !n.is_empty() &&
                !used_cte_names.contains(ascii_to_lower(n)) &&
                !(select_has_wildcard &&
                wc_base_col_names.contains(ascii_to_lower(n))) => {
                used_cte_names.set(ascii_to_lower(n), true)
                Some(n)
              }
              _ => Some(alloc_cte_internal())
            }
          }
        } else {
          match comp.name {
            Some(n) => {
              if !n.is_empty() {
                used_cte_names.set(ascii_to_lower(n), true)
              }
              Some(n)
            }
            None =>
              if comp.window is None &&
                is_bare_source_col_ref(comp.expr, select_ctx.bindings, []) {
                Some(
                  self.alloc_internal_col_name(
                    used_cte_names, reserved_internal_names,
                  ),
                )
              } else {
                None
              }
          }
        }
        match target_name {
          Some(out_name) => {
            let q_alias = match self.quote_ident(out_name, comp.span) {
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
            let (aff_p, coll_p, lost_a) = self.stage_col_provenance(
              stage,
              cid,
              comp.span,
            )
            pos_cols.push(
              Some({
                phys_name: out_name,
                projected_with_wildcard_same_name: select_has_wildcard &&
                !force_alias_extra_singles,
                lost_affinity: lost_a,
                affinity_prov: aff_p,
                collation_prov: coll_p,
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
    // Wildcard deduplication: skip unmodified CTE column already covered by the same `tref`'s `*`
    // (including base-column-colliding computes downgraded to `_expr_k` inside an open-`*` CTE;
    // explicit outer renames create a fresh `Compute` cid handled in the `comp_opt` branch above).
    if (!is_cte || !force_alias_extra_singles) &&
      src_info.skip_when_wildcard_selected {
      let same_tref_wc = match src_info.owner_tref_id {
        Some(tid) =>
          selected_wc_trefs.contains(
            resolve_inlined_tref_id(tid, stage.inlined_tref_map),
          )
        None => false
      }
      if same_tref_wc {
        pos_cols.push(
          Some({
            phys_name: src_info.phys_name,
            projected_with_wildcard_same_name: true,
            lost_affinity: src_info.lost_affinity,
            affinity_prov: src_info.affinity_prov,
            collation_prov: src_info.collation_prov,
          }),
        )
        continue
      }
    }
    let q_phys = match self.quote_ident(src_info.phys_name, meta.span) {
      Ok(q) => q
      Err(e) => return Err(e)
    }
    let col_expr_sql = if (
        is_multi_table ||
        (
          self.dialect == Clickhouse &&
          needs_order_by_qualification(select_ctx, src_info.phys_name, cid)
        )
      ) &&
      !src_info.table_qualifier.is_empty() {
      src_info.table_qualifier + "." + q_phys
    } else {
      q_phys
    }
    let desired_name : String? = if is_cte {
      if force_alias_extra_singles && select_has_wildcard {
        Some(alloc_cte_internal())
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
          Some(alloc_cte_internal())
        }
      }
    } else {
      match meta.name {
        Some(n) if !n.is_empty() => used_cte_names.set(ascii_to_lower(n), true)
        _ =>
          if !src_info.phys_name.is_empty() {
            used_cte_names.set(ascii_to_lower(src_info.phys_name), true)
          }
      }
      meta.name
    }
    match desired_name {
      Some(out_name) => {
        let q_out = match self.quote_ident(out_name, meta.span) {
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
            lost_affinity: src_info.lost_affinity,
            affinity_prov: src_info.affinity_prov,
            collation_prov: src_info.collation_prov,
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
            lost_affinity: src_info.lost_affinity,
            affinity_prov: src_info.affinity_prov,
            collation_prov: src_info.collation_prov,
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
      let q_guard = match self.quote_ident(guard_name, span) {
        Ok(q) => q
        Err(e) => return Err(e)
      }
      items.push(Expr("COUNT(*)", Some(q_guard)))
    }
  }
  // Optional synthesized rank column (`ROW_NUMBER() OVER (...) AS _expr_k` or `_mp_expr_k`
  // when isolated inside an open-`*` CTE) for partitioned `take`.
  let mut extra_rank_phys : String? = None
  match extra_rank_proj {
    Some((rank_sql, rank_cid)) => {
      let rank_name = alloc_cte_internal()
      let q_rank = match self.quote_ident(rank_name, span) {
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
  // Determine whether `stage.qualifies` has any live window function in `SELECT` or `QUALIFY`.
  // BigQuery forbids `QUALIFY` when an analytic function appears ONLY in `ORDER BY` (and folding
  // `QUALIFY` into `WHERE` would alter window inputs). Inside closed CTEs, project window-dependent
  // `ORDER BY` expressions as hidden columns (`pos_cols` unchanged); if no live window exists
  // anywhere (neither SELECT, QUALIFY, nor ORDER BY), safely fold `stage.qualifies` into `WHERE`.
  let mut has_live_window_in_stage = extra_rank_proj is Some(_)
  if !has_live_window_in_stage && !stage.window_computes.is_empty() {
    for cid in select_cids {
      if depends_on_window(stage, cid) {
        has_live_window_in_stage = true
        break
      }
    }
    if !has_live_window_in_stage {
      for pred in stage.qualifies {
        if expr_depends_on_window(stage, pred) {
          has_live_window_in_stage = true
          break
        }
      }
    }
  }
  if !has_live_window_in_stage &&
    !stage.qualifies.is_empty() &&
    !stage.window_computes.is_empty() &&
    emit_order_by &&
    stage.distinct_on.is_empty() {
    let order_win_cids : Array[Int32] = []
    let ow_seen : Map[Int32, Bool] = Map([])
    for cs in stage.order_by {
      if depends_on_window(stage, cs.column) && !ow_seen.contains(cs.column) {
        ow_seen.set(cs.column, true)
        order_win_cids.push(cs.column)
      }
    }
    if !order_win_cids.is_empty() {
      if is_cte {
        let ow_ctx = self.build_stage_expr_ctx(
          stage,
          order_win_cids,
          ch_pre_alias_map,
          false,
          is_multi_table,
          stage.has_aggregate,
          true,
        )
        for ow_cid in order_win_cids {
          let ow_span = match self.query.column_meta(ow_cid) {
            Some(m) => m.span
            None => span
          }
          let rendered = match
            render_expr({ kind: ColumnRef(ow_cid), span: ow_span, }, ow_ctx) {
            Ok(r) => r
            Err(e) => return Err(e)
          }
          let hidden_name = alloc_cte_internal()
          let q_hidden = match self.quote_ident(hidden_name, ow_span) {
            Ok(q) => q
            Err(e) => return Err(e)
          }
          items.push(Expr(rendered.sql, Some(q_hidden)))
          record_output_alias(hidden_name, ow_cid)
        }
        if self.dialect == Oracle && items.length() > 1 {
          for idx in 0..<items.length() {
            if items[idx] is Wildcard {
              for cid in select_cids {
                if self.is_wildcard_cid(cid) {
                  match self.resolve_wildcard_tref_id(stage, cid) {
                    Some(tid) =>
                      match stage.active_tref_quals.get(tid) {
                        Some(q_alias) => items[idx] = TableWildcard(q_alias)
                        None => ()
                      }
                    None => ()
                  }
                  break
                }
              }
            }
          }
        }
        has_live_window_in_stage = true
      } else {
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "cannot apply post-window `filter` when a window expression is only referenced in `sort` while wildcard `*` remains open",
            span,
            hint="close the schema with an explicit `select { ... }`",
          ),
        )
      }
    }
  }
  let fold_qualifies_to_where = !stage.qualifies.is_empty() &&
    !has_live_window_in_stage
  // Render `WHERE` predicates (aggregates strictly disallowed, B6; ClickHouse alias-capture protected).
  let eff_wheres : Array[@rq.Expr] = stage.wheres.copy()
  if fold_qualifies_to_where {
    for pred in stage.qualifies {
      eff_wheres.push(pred)
    }
  }
  let where_sqls : Array[String] = []
  if !eff_wheres.is_empty() {
    let where_cids : Array[Int32] = []
    let wseen : Map[Int32, Bool] = Map([])
    for pred in eff_wheres {
      collect_expr_cids(pred, where_cids, wseen)
    }
    let where_ctx = self.build_stage_expr_ctx(
      stage,
      where_cids,
      if self.dialect == Clickhouse {
        Some(select_alias_map)
      } else {
        None
      },
      self.dialect == Clickhouse && select_has_wildcard,
      is_multi_table,
      false,
      false,
      context=Predicate,
    )
    let multiple_wheres = eff_wheres.length() > 1
    for pred in eff_wheres {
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
      Generic => "INT"
      Sqlite => "INTEGER"
      Postgres | Duckdb | Ansi | Snowflake | Redshift | Glaredb => "BIGINT"
      Mysql => "SIGNED"
      Clickhouse => "Int64"
      Bigquery => "INT64"
      Mssql => "BIGINT"
      Oracle => "NUMBER(19)"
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
      let gb_sql = if self.dialect == Mssql &&
        (is_const_int || stage_cid_is_pure_constant(stage, pcid, meta.span)) {
        // SQL Server rejects constant expressions in `GROUP BY` (Error 164); `(SELECT NULL)` is valid.
        "(SELECT NULL)"
      } else if is_const_int {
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
      context=Predicate,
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
  // Render `QUALIFY` predicates (DuckDB, BigQuery & Snowflake post-window filters, Alias Capture protected).
  let qualify_sqls : Array[String] = []
  if !stage.qualifies.is_empty() && !fold_qualifies_to_where {
    let qualify_cids : Array[Int32] = []
    let qseen : Map[Int32, Bool] = Map([])
    for pred in stage.qualifies {
      collect_expr_cids(pred, qualify_cids, qseen)
    }
    let qualify_ctx = self.build_stage_expr_ctx(
      stage,
      qualify_cids,
      Some(select_alias_map),
      select_has_wildcard,
      is_multi_table,
      stage.has_aggregate,
      true,
      context=Predicate,
    )
    let multiple_qualifies = stage.qualifies.length() > 1
    for pred in stage.qualifies {
      let r = match render_expr(pred, qualify_ctx) {
        Ok(v) => v
        Err(e) => return Err(e)
      }
      let q_sql = if multiple_qualifies && r.prec < PREC_AND {
        "(" + r.sql + ")"
      } else {
        r.sql
      }
      qualify_sqls.push(q_sql)
    }
  }
  // Render PostgreSQL `DISTINCT ON` + paired `ORDER BY`, or standard `ORDER BY` with Alias Capture protection.
  let distinct_on_sqls : Array[String] = []
  let order_items : Array[SqlOrderItem] = []
  if !stage.distinct_on.is_empty() {
    let d_cids : Array[Int32] = []
    for cid in stage.distinct_on {
      d_cids.push(cid)
    }
    for cs in stage.distinct_on_order {
      d_cids.push(cs.column)
    }
    let distinct_ctx = self.build_stage_expr_ctx(
      stage,
      d_cids,
      Some(select_alias_map),
      select_has_wildcard,
      is_multi_table,
      false,
      false,
    )
    let distinct_order_ctx = self.build_stage_expr_ctx(
      stage,
      d_cids,
      Some(select_alias_map),
      select_has_wildcard,
      is_multi_table,
      false,
      has_windows,
    )
    for dcid in stage.distinct_on {
      let meta = match self.require_column_meta(dcid, span) {
        Ok(m) => m
        Err(e) => return Err(e)
      }
      let r = match
        render_expr({ kind: ColumnRef(dcid), span: meta.span, }, distinct_ctx) {
        Ok(v) => v
        Err(e) => return Err(e)
      }
      distinct_on_sqls.push(r.sql)
    }
    for cs in stage.distinct_on_order {
      let meta = match self.require_column_meta(cs.column, span) {
        Ok(m) => m
        Err(e) => return Err(e)
      }
      let r = match
        render_expr(
          { kind: ColumnRef(cs.column), span: meta.span, },
          distinct_order_ctx,
        ) {
        Ok(v) => v
        Err(e) => return Err(e)
      }
      order_items.push({ sql: r.sql, direction: cs.direction, })
    }
  } else if emit_order_by && !stage.order_by.is_empty() {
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
                  match self.quote_ident(out_alias, meta.span) {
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
  let pagination : SqlPagination = match stage.take {
    Some(clause) => plan_pagination(clause, self.dialect)
    None => NoPagination
  }
  Ok(
    (
      {
        distinct_on: distinct_on_sqls,
        items,
        from: Some(stage.from_sql),
        joins: stage.joins.copy(),
        wheres: where_sqls,
        group_by: group_by_sqls,
        havings: having_sqls,
        qualifies: qualify_sqls,
        order_by: order_items,
        pagination,
      },
      pos_cols,
      extra_rank_phys,
    ),
  )
}

///|
/// Recursively check whether `expr` contains any raw `SString` after expanding all in-stage
/// compute maps (`post_agg_computes`, `agg_computes`, `window_computes` incl. `partition`/`sort`,
/// and `stage_computes`), cycle-safely.
fn stage_expr_contains_any_sstring(
  stage : StageState,
  expr : @rq.Expr,
  visited : Map[Int32, Bool],
) -> Bool {
  match expr.kind {
    SString(_) => true
    ColumnRef(cid) => {
      if visited.contains(cid) {
        return false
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
          visited.set(cid, true)
          let mut found = stage_expr_contains_any_sstring(
            stage,
            comp.expr,
            visited,
          )
          if !found {
            match comp.window {
              Some(win) => {
                for pcid in win.partition {
                  if stage_expr_contains_any_sstring(
                      stage,
                      { kind: ColumnRef(pcid), span: comp.span, },
                      visited,
                    ) {
                    found = true
                    break
                  }
                }
                if !found {
                  for cs in win.sort {
                    if stage_expr_contains_any_sstring(
                        stage,
                        { kind: ColumnRef(cs.column), span: comp.span, },
                        visited,
                      ) {
                      found = true
                      break
                    }
                  }
                }
              }
              None => ()
            }
          }
          visited.remove(cid)
          found
        }
        None => false
      }
    }
    Unary(_, inner) | Cast(inner, _) =>
      stage_expr_contains_any_sstring(stage, inner, visited)
    Binary(_, l, r) =>
      stage_expr_contains_any_sstring(stage, l, visited) ||
      stage_expr_contains_any_sstring(stage, r, visited)
    BuiltinCall(_, args) | Array(args) => {
      for a in args {
        if stage_expr_contains_any_sstring(stage, a, visited) {
          return true
        }
      }
      false
    }
    Case(branches, otherwise) => {
      for br in branches {
        let (c, v) = br
        if stage_expr_contains_any_sstring(stage, c, visited) ||
          stage_expr_contains_any_sstring(stage, v, visited) {
          return true
        }
      }
      match otherwise {
        Some(o) => stage_expr_contains_any_sstring(stage, o, visited)
        None => false
      }
    }
    FString(parts) => {
      for p in parts {
        match p {
          Expr(e, _) =>
            if stage_expr_contains_any_sstring(stage, e, visited) {
              return true
            }
          Literal(_) => ()
        }
      }
      false
    }
    Range(s_opt, e_opt) => {
      let s_has = match s_opt {
        Some(s) => stage_expr_contains_any_sstring(stage, s, visited)
        None => false
      }
      let e_has = match e_opt {
        Some(e) => stage_expr_contains_any_sstring(stage, e, visited)
        None => false
      }
      s_has || e_has
    }
    Literal(_) | Param(_) => false
  }
}

///|
/// Check whether `stage` projects, filters, groups, or has `HAVING`/aggregate/window
/// expressions containing any raw `SString` on `cids`.
fn stage_projects_sstring(
  stage : StageState,
  cids : Array[Int32],
  span : @syntax.Span,
) -> Bool {
  if stage.has_join_on_sstring {
    return true
  }
  if stage.has_take {
    for cs in stage.order_by {
      if stage_expr_contains_any_sstring(
          stage,
          { kind: ColumnRef(cs.column), span, },
          Map([]),
        ) {
        return true
      }
    }
  }
  for pred in stage.wheres {
    if stage_expr_contains_any_sstring(stage, pred, Map([])) {
      return true
    }
  }
  for pred in stage.havings {
    if stage_expr_contains_any_sstring(stage, pred, Map([])) {
      return true
    }
  }
  for gcid in stage.group_by {
    if stage_expr_contains_any_sstring(
        stage,
        { kind: ColumnRef(gcid), span, },
        Map([]),
      ) {
      return true
    }
  }
  for cid in cids {
    if stage_expr_contains_any_sstring(
        stage,
        { kind: ColumnRef(cid), span, },
        Map([]),
      ) {
      return true
    }
  }
  false
}

///|
/// Compute `(affinity_prov, collation_prov, lost_affinity)` for `cid` in `stage`
/// (cycle-safe against malformed compute chains).
fn Planner::stage_col_provenance(
  self : Planner,
  stage : StageState,
  cid : Int32,
  span : @syntax.Span,
) -> (SqliteAffinityProv, SqliteCollationProv, Bool) {
  self.stage_col_provenance_inner(stage, cid, span, Map([]))
}

///|
fn Planner::stage_col_provenance_inner(
  self : Planner,
  stage : StageState,
  cid : Int32,
  span : @syntax.Span,
  visited : Map[Int32, Bool],
) -> (SqliteAffinityProv, SqliteCollationProv, Bool) {
  if visited.contains(cid) {
    return (Unknown, NoCollation, false)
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
        visited.set(cid, true)
        let has_ss = self.expr_has_explicit_sstring_in_stage(
          stage,
          comp.expr,
          visited,
        )
        visited.remove(cid)
        let coll : SqliteCollationProv = if has_ss {
          OpaqueSString
        } else {
          NoCollation
        }
        return (KnownNone, coll, false)
      }
      visited.set(cid, true)
      let res = self.expr_col_provenance_inner(stage, comp.expr, visited)
      visited.remove(cid)
      res
    }
    None =>
      match self.lookup_stage_source_col(stage, cid) {
        Some(info) =>
          (info.affinity_prov, info.collation_prov, info.lost_affinity)
        None => {
          let _ = span
          (Unknown, NoCollation, false)
        }
      }
  }
}

///|
/// Check whether `expr` (recursively expanding in-stage computes, cycle-safely) contains
/// any raw `SString` subexpression. In SQLite, an explicit `COLLATE` clause inside a
/// subexpression (e.g. `COALESCE(x COLLATE NOCASE, 'z')`, `CASE ...`, `lower(x COLLATE NOCASE)`,
/// `MAX(x COLLATE NOCASE)`) propagates `EP_Collate` upward through compound expressions.
fn Planner::expr_has_explicit_sstring_in_stage(
  self : Planner,
  stage : StageState,
  expr : @rq.Expr,
  visited : Map[Int32, Bool],
) -> Bool {
  match expr.kind {
    SString(_) => true
    ColumnRef(inner_cid) => {
      if visited.contains(inner_cid) {
        return false
      }
      let comp_opt : @rq.Compute? = match
        stage.post_agg_computes.get(inner_cid) {
        Some(c) => Some(c)
        None =>
          match stage.agg_computes.get(inner_cid) {
            Some(c) => Some(c)
            None =>
              match stage.window_computes.get(inner_cid) {
                Some(c) => Some(c)
                None => stage.stage_computes.get(inner_cid)
              }
          }
      }
      match comp_opt {
        Some(comp) => {
          visited.set(inner_cid, true)
          let has_ss = self.expr_has_explicit_sstring_in_stage(
            stage,
            comp.expr,
            visited,
          )
          visited.remove(inner_cid)
          has_ss
        }
        None => false
      }
    }
    Unary(_, inner) | Cast(inner, _) =>
      self.expr_has_explicit_sstring_in_stage(stage, inner, visited)
    Binary(_, l, r) =>
      self.expr_has_explicit_sstring_in_stage(stage, l, visited) ||
      self.expr_has_explicit_sstring_in_stage(stage, r, visited)
    BuiltinCall(_, args) | Array(args) => {
      for a in args {
        if self.expr_has_explicit_sstring_in_stage(stage, a, visited) {
          return true
        }
      }
      false
    }
    Case(branches, otherwise) => {
      for br in branches {
        let (c, v) = br
        if self.expr_has_explicit_sstring_in_stage(stage, c, visited) ||
          self.expr_has_explicit_sstring_in_stage(stage, v, visited) {
          return true
        }
      }
      match otherwise {
        Some(o) => self.expr_has_explicit_sstring_in_stage(stage, o, visited)
        None => false
      }
    }
    FString(parts) => {
      for p in parts {
        match p {
          Expr(e, _) =>
            if self.expr_has_explicit_sstring_in_stage(stage, e, visited) {
              return true
            }
          Literal(_) => ()
        }
      }
      false
    }
    Range(s_opt, e_opt) => {
      let s_has = match s_opt {
        Some(s) => self.expr_has_explicit_sstring_in_stage(stage, s, visited)
        None => false
      }
      let e_has = match e_opt {
        Some(e) => self.expr_has_explicit_sstring_in_stage(stage, e, visited)
        None => false
      }
      s_has || e_has
    }
    Literal(_) | Param(_) => false
  }
}

///|
fn Planner::expr_col_provenance_inner(
  self : Planner,
  stage : StageState,
  expr : @rq.Expr,
  visited : Map[Int32, Bool],
) -> (SqliteAffinityProv, SqliteCollationProv, Bool) {
  match expr.kind {
    ColumnRef(inner_cid) =>
      self.stage_col_provenance_inner(stage, inner_cid, expr.span, visited)
    Unary(Pos, inner) => {
      let (_, coll, _) = self.expr_col_provenance_inner(stage, inner, visited)
      // Unary `+` strips affinity (`NONE`) while preserving SQLite collation.
      (KnownNone, coll, false)
    }
    Cast(inner, raw_ty) => {
      let (_, inner_coll, _) = self.expr_col_provenance_inner(
        stage, inner, visited,
      )
      // In SQLite, `CAST(col AS type)` preserves `col`'s collation while imposing `type`'s affinity.
      let aff = sqlite_cast_affinity(raw_ty, expr.span)
      let aff_prov : SqliteAffinityProv = if aff == "NONE" {
        KnownNone
      } else {
        KnownCast(aff)
      }
      (aff_prov, inner_coll, false)
    }
    Binary(DivInt, _, _) => {
      // On SQLite, `//` compiles to `CAST(a / b AS INTEGER)` (`INTEGER` affinity).
      let coll : SqliteCollationProv = if self.expr_has_explicit_sstring_in_stage(
          stage, expr, visited,
        ) {
        OpaqueSString
      } else {
        NoCollation
      }
      (KnownCast("INTEGER"), coll, false)
    }
    SString(_) => (Unknown, OpaqueSString, false)
    _ =>
      if self.expr_has_explicit_sstring_in_stage(stage, expr, visited) {
        (KnownNone, OpaqueSString, false)
      } else {
        (KnownNone, NoCollation, false)
      }
  }
}

///|
/// Return `true` when `expr` directly references a SQLite `lost_affinity` column
/// (unwrapped through pass-through `ColumnRef` computes; explicit unary `+` terminates
/// affinity tracking because `+x` already strips comparison affinity in SQLite).
fn Planner::expr_is_lost_affinity_col(
  self : Planner,
  stage : StageState,
  expr : @rq.Expr,
  visited : Map[Int32, Bool],
) -> Bool {
  match expr.kind {
    ColumnRef(cid) => {
      if visited.contains(cid) {
        return false
      }
      let comp_opt : @rq.Compute? = match stage.post_agg_computes.get(cid) {
        Some(c) => Some(c)
        None => stage.stage_computes.get(cid)
      }
      match comp_opt {
        Some(comp) => {
          visited.set(cid, true)
          let r = self.expr_is_lost_affinity_col(stage, comp.expr, visited)
          visited.remove(cid)
          r
        }
        None =>
          match self.lookup_stage_source_col(stage, cid) {
            Some(info) => info.lost_affinity
            None => false
          }
      }
    }
    _ => false
  }
}

///|
/// Reject SQLite affinity-sensitive comparisons (`==`/`!=`/`<`/`<=`/`>`/`>=`/`std.in`)
/// or opaque `SString` expressions while a column whose affinity was stripped with `+`
/// remains visible in scope.
fn Planner::check_sqlite_lost_affinity_expr(
  self : Planner,
  stage : StageState,
  expr : @rq.Expr,
  span : @syntax.Span,
) -> Result[Unit, SqlError] {
  let mut any_lost = false
  for _, info in stage.source_cols {
    if info.lost_affinity {
      any_lost = true
      break
    }
  }
  if !any_lost {
    return Ok(())
  }
  self.check_sqlite_lost_affinity_expr_inner(stage, expr, span)
}

///|
fn Planner::check_sqlite_lost_affinity_expr_inner(
  self : Planner,
  stage : StageState,
  expr : @rq.Expr,
  span : @syntax.Span,
) -> Result[Unit, SqlError] {
  let reject = fn(sp : @syntax.Span) -> Result[Unit, SqlError] {
    Err(
      SqlError::new(
        UnsupportedFeature,
        "SQLite cannot prove comparison affinity equivalence on a column whose affinity was stripped across compound `append`/`loop` arms",
        sp,
        hint="explicitly cast both branches (e.g. `as int` or `as text`) or use the same source table column in both arms",
      ),
    )
  }
  match expr.kind {
    Binary(op, lhs, rhs) => {
      let is_cmp = match op {
        Eq | Ne | Lt | Lte | Gt | Gte | In => true
        _ => false
      }
      let is_null_cmp = match (lhs.kind, rhs.kind) {
        (Literal(Null), _) | (_, Literal(Null)) => true
        _ => false
      }
      if is_cmp && !is_null_cmp {
        if self.expr_is_lost_affinity_col(stage, lhs, Map([])) ||
          self.expr_is_lost_affinity_col(stage, rhs, Map([])) {
          return reject(expr.span)
        }
        if op == In {
          match rhs.kind {
            Array(items) =>
              for it in items {
                if self.expr_is_lost_affinity_col(stage, it, Map([])) {
                  return reject(expr.span)
                }
              }
            Range(s_opt, e_opt) => {
              match s_opt {
                Some(s) if self.expr_is_lost_affinity_col(stage, s, Map([])) =>
                  return reject(expr.span)
                _ => ()
              }
              match e_opt {
                Some(e) if self.expr_is_lost_affinity_col(stage, e, Map([])) =>
                  return reject(expr.span)
                _ => ()
              }
            }
            _ => ()
          }
        }
      }
      match self.check_sqlite_lost_affinity_expr_inner(stage, lhs, span) {
        Ok(_) => self.check_sqlite_lost_affinity_expr_inner(stage, rhs, span)
        Err(e) => Err(e)
      }
    }
    BuiltinCall(name, args) => {
      if (name == "std.any" || name == "std.every") && !args.is_empty() {
        // On SQLite, `std.any` / `std.every` compile to `MAX(x <> 0)` / `MIN(x <> 0)`,
        // which depend on `x`'s column affinity (e.g. TEXT `'0' <> 0` is FALSE vs `+'0' <> 0` TRUE).
        if self.expr_is_lost_affinity_col(stage, args[0], Map([])) {
          return reject(expr.span)
        }
      }
      if name == "std.in" && !args.is_empty() {
        if self.expr_is_lost_affinity_col(stage, args[0], Map([])) {
          return reject(expr.span)
        }
        if args.length() >= 2 {
          match args[1].kind {
            Array(items) =>
              for it in items {
                if self.expr_is_lost_affinity_col(stage, it, Map([])) {
                  return reject(expr.span)
                }
              }
            Range(s_opt, e_opt) => {
              match s_opt {
                Some(s) if self.expr_is_lost_affinity_col(stage, s, Map([])) =>
                  return reject(expr.span)
                _ => ()
              }
              match e_opt {
                Some(e) if self.expr_is_lost_affinity_col(stage, e, Map([])) =>
                  return reject(expr.span)
                _ => ()
              }
            }
            _ =>
              if self.expr_is_lost_affinity_col(stage, args[1], Map([])) {
                return reject(expr.span)
              }
          }
        }
      }
      for a in args {
        match self.check_sqlite_lost_affinity_expr_inner(stage, a, span) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
      }
      Ok(())
    }
    Unary(_, inner) | Cast(inner, _) =>
      self.check_sqlite_lost_affinity_expr_inner(stage, inner, span)
    Case(branches, otherwise) => {
      for br in branches {
        let (c, v) = br
        match self.check_sqlite_lost_affinity_expr_inner(stage, c, span) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
        match self.check_sqlite_lost_affinity_expr_inner(stage, v, span) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
      }
      match otherwise {
        Some(o) => self.check_sqlite_lost_affinity_expr_inner(stage, o, span)
        None => Ok(())
      }
    }
    SString(_) =>
      // A `lost_affinity` column is visible in the current SQL scope (checked by caller);
      // raw SQL text inside `SString` can reference visible columns directly (e.g. `s"x = '1'"`)
      // as well as via interpolation (`s"{x} = '1'"`), so treat any scalar `SString` as opaque.
      reject(expr.span)
    FString(parts) => {
      for p in parts {
        match p {
          Expr(e, _) =>
            match self.check_sqlite_lost_affinity_expr_inner(stage, e, span) {
              Ok(_) => ()
              Err(e2) => return Err(e2)
            }
          Literal(_) => ()
        }
      }
      Ok(())
    }
    Array(items) => {
      for it in items {
        match self.check_sqlite_lost_affinity_expr_inner(stage, it, span) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
      }
      Ok(())
    }
    Range(s_opt, e_opt) => {
      match s_opt {
        Some(s) =>
          match self.check_sqlite_lost_affinity_expr_inner(stage, s, span) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
        None => ()
      }
      match e_opt {
        Some(e) => self.check_sqlite_lost_affinity_expr_inner(stage, e, span)
        None => Ok(())
      }
    }
    ColumnRef(_) | Literal(_) | Param(_) => Ok(())
  }
}

///|
/// Return `true` when `left_aff` and `right_aff` are provably identical SQLite affinities,
/// allowing bare column projection in a SQLite compound `append` CTE without `+col`.
fn sqlite_affinities_provably_same(
  left_aff : SqliteAffinityProv,
  right_aff : SqliteAffinityProv,
) -> Bool {
  match (left_aff, right_aff) {
    (ExternCol(p1, c1), ExternCol(p2, c2)) => p1 == p2 && c1 == c2
    (KnownCast(a1), KnownCast(a2)) => a1 == a2
    (KnownNone, KnownNone) => true
    _ => false
  }
}

///|
/// Wrap a `SqlSelectItem::Expr` in SQLite unary `+(...)` to suppress compound-view
/// `RealAffinity` coercion while preserving exact runtime storage class and `COLLATE`.
fn wrap_select_item_unary_plus(
  item : SqlSelectItem,
  alias_sql_opt : String?,
) -> SqlSelectItem {
  match item {
    Expr(expr_sql, existing_alias) => {
      let target_alias = match alias_sql_opt {
        Some(_) => alias_sql_opt
        None => existing_alias
      }
      Expr("+(" + expr_sql + ")", target_alias)
    }
    other => other
  }
}

///|
/// Result of planning a `Transform::SetOp`.
priv enum SetOpOutcome {
  Done(SqlBody, Array[CtePosCol?], Bool, UnmatSStringKind)
  Continue(StageState)
}

///|
/// Check whether `stage` has any shared window computation across `proj_cids`.
fn stage_has_shared_window_on(
  stage : StageState,
  dialect : Dialect,
  proj_cids : Array[Int32],
) -> Bool {
  if stage.window_computes.is_empty() {
    return false
  }
  let win_uses : Map[Int32, Int32] = Map([])
  for cid in proj_cids {
    count_stage_window_uses(stage, dialect, cid, win_uses)
  }
  for _, cnt in win_uses {
    if cnt >= 2 {
      return true
    }
  }
  false
}

///|
/// Dialect-weighted transitive counter for non-window computes (`post_agg_computes`,
/// `agg_computes`, `stage_computes`) reachable from `cid` (cycle-safe).
fn count_stage_compute_uses_inner(
  stage : StageState,
  dialect : Dialect,
  cid : Int32,
  weight : Int32,
  counts : Map[Int32, Int32],
  visiting : Map[Int32, Bool],
) -> Unit {
  if weight <= 0 || visiting.contains(cid) {
    return
  }
  let comp_opt : @rq.Compute? = match stage.post_agg_computes.get(cid) {
    Some(c) => Some(c)
    None =>
      match stage.agg_computes.get(cid) {
        Some(c) => Some(c)
        None => stage.stage_computes.get(cid)
      }
  }
  match comp_opt {
    Some(comp) => {
      let prev = match counts.get(cid) {
        Some(v) => v
        None => 0
      }
      counts.set(cid, sat_add_pos(prev, weight))
      visiting.set(cid, true)
      let child_counts : Map[Int32, Int32] = Map([])
      count_expr_cid_refs(comp.expr, dialect, child_counts)
      for rcid, mult in child_counts {
        count_stage_compute_uses_inner(
          stage,
          dialect,
          rcid,
          sat_mul_pos(weight, mult),
          counts,
          visiting,
        )
      }
      visiting.remove(cid)
    }
    None => ()
  }
}

///|
/// Check whether `cid` (in `post_agg_computes` / `agg_computes` / `stage_computes`)
/// transitively references any `cid` in `targets`.
fn stage_compute_depends_on_set(
  stage : StageState,
  cid : Int32,
  targets : Map[Int32, Bool],
  visiting : Map[Int32, Bool],
) -> Bool {
  if targets.contains(cid) {
    return true
  }
  if visiting.contains(cid) {
    return false
  }
  let comp_opt : @rq.Compute? = match stage.post_agg_computes.get(cid) {
    Some(c) => Some(c)
    None => stage.stage_computes.get(cid)
  }
  match comp_opt {
    Some(comp) => {
      visiting.set(cid, true)
      let refs : Array[Int32] = []
      let rseen : Map[Int32, Bool] = Map([])
      collect_expr_cids(comp.expr, refs, rseen)
      let mut found = false
      for rcid in refs {
        if stage_compute_depends_on_set(stage, rcid, targets, visiting) {
          found = true
          break
        }
      }
      visiting.remove(cid)
      found
    }
    None => false
  }
}

///|
/// Split a closed left-hand `SetOp` stage into a preliminary CTE whenever `left_cids`
/// evaluates any `window_compute` or `SString`-containing compute `>= 2` weighted times,
/// deferring outer wrapper computes to a fresh stage so every window and volatile UDF
/// evaluates at most once.
fn Planner::prepare_closed_left_setop_stage(
  self : Planner,
  stage : StageState,
  left_cids : Array[Int32],
  sspan : @syntax.Span,
) -> Result[StageState, SqlError] {
  let mut cur = stage
  // 1. Split shared window computations (matching `compute_closed_cte_window_split`).
  if stage_has_shared_window_on(cur, self.dialect, left_cids) {
    let (base_cids, next_deferred) = compute_closed_cte_window_split(
      cur,
      self.dialect,
      left_cids,
    )
    let (base_sel, base_pcols, _) = match
      self.render_stage_select(
        cur,
        base_cids,
        cur.has_take,
        true,
        false,
        true,
        None,
        sspan,
      ) {
      Ok(t) => t
      Err(e) => return Err(e)
    }
    let cte_name = match self.alloc_cte_name(sspan) {
      Ok(n) => n
      Err(e) => return Err(e)
    }
    let q_cte = match self.quote_ident(cte_name, sspan) {
      Ok(q) => q
      Err(e) => return Err(e)
    }
    let was_mat = self.cte_needs_sqlite_materialized(cur, base_cids, sspan)
    match self.push_cte(cte_name, Select(base_sel), was_mat, sspan) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
    let next_src : Map[Int32, SourceColInfo] = Map([])
    for idx in 0..<base_cids.length() {
      match base_pcols[idx] {
        Some(pcol) =>
          next_src.set(base_cids[idx], {
            phys_name: pcol.phys_name,
            table_qualifier: q_cte,
            skip_when_wildcard_selected: false,
            owner_tref_id: None,
            lost_affinity: pcol.lost_affinity,
            affinity_prov: pcol.affinity_prov,
            collation_prov: pcol.collation_prov,
          })
        None =>
          return Err(
            SqlError::new(
              InvalidIr,
              "missing physical CTE column name for left set-op shared window cid \{base_cids[idx]}",
              sspan,
            ),
          )
      }
    }
    cur = StageState::new_from_cte(
      cte_name,
      q_cte,
      next_src,
      Map([]),
      Map([]),
      Map([]),
      Map([]),
      next_deferred,
      [],
      inlined_setop_trefs=cur.inlined_setop_trefs,
      unmat_sstring_source=classify_stage_cte_unmat_sstring(
        cur, base_cids, was_mat, sspan,
      ),
    )
  }
  // 2. Split shared `SString` computes (weighted across `stage_computes`, `agg_computes`, `post_agg_computes`).
  if !cur.stage_computes.is_empty() ||
    !cur.agg_computes.is_empty() ||
    !cur.post_agg_computes.is_empty() {
    let counts : Map[Int32, Int32] = Map([])
    for cid in left_cids {
      count_stage_compute_uses_inner(cur, self.dialect, cid, 1, counts, Map([]))
    }
    let reused_ss : Map[Int32, Bool] = Map([])
    for cid, cnt in counts {
      if cnt >= 2 &&
        stage_expr_contains_any_sstring(
          cur,
          { kind: ColumnRef(cid), span: sspan, },
          Map([]),
        ) {
        reused_ss.set(cid, true)
      }
    }
    if !reused_ss.is_empty() {
      let base_cids : Array[Int32] = []
      let proj_seen : Map[Int32, Bool] = Map([])
      let next_deferred : Map[Int32, @rq.Compute] = Map([])
      let defer_visited : Map[Int32, Bool] = Map([])
      let worklist : Array[Int32] = []
      for cid in left_cids {
        worklist.push(cid)
      }
      let mut cursor : Int32 = 0
      while cursor < worklist.length() {
        let cid = worklist[cursor]
        cursor += 1
        let wrapper_opt : @rq.Compute? = if reused_ss.contains(cid) ||
          cur.agg_computes.contains(cid) {
          None
        } else {
          match cur.post_agg_computes.get(cid) {
            Some(c) => Some(c)
            None => cur.stage_computes.get(cid)
          }
        }
        match wrapper_opt {
          Some(comp) if stage_compute_depends_on_set(
              cur,
              cid,
              reused_ss,
              Map([]),
            ) =>
            if !defer_visited.contains(cid) {
              defer_visited.set(cid, true)
              next_deferred.set(cid, comp)
              let refs : Array[Int32] = []
              let rseen : Map[Int32, Bool] = Map([])
              collect_expr_cids(comp.expr, refs, rseen)
              for rcid in refs {
                worklist.push(rcid)
              }
            }
          _ =>
            if !proj_seen.contains(cid) {
              proj_seen.set(cid, true)
              base_cids.push(cid)
            }
        }
      }
      let (base_sel, base_pcols, _) = match
        self.render_stage_select(
          cur,
          base_cids,
          cur.has_take,
          true,
          false,
          true,
          None,
          sspan,
        ) {
        Ok(t) => t
        Err(e) => return Err(e)
      }
      let cte_name = match self.alloc_cte_name(sspan) {
        Ok(n) => n
        Err(e) => return Err(e)
      }
      let q_cte = match self.quote_ident(cte_name, sspan) {
        Ok(q) => q
        Err(e) => return Err(e)
      }
      let was_mat = self.dialect == Sqlite
      match self.push_cte(cte_name, Select(base_sel), was_mat, sspan) {
        Ok(_) => ()
        Err(e) => return Err(e)
      }
      let next_src : Map[Int32, SourceColInfo] = Map([])
      for idx in 0..<base_cids.length() {
        match base_pcols[idx] {
          Some(pcol) =>
            next_src.set(base_cids[idx], {
              phys_name: pcol.phys_name,
              table_qualifier: q_cte,
              skip_when_wildcard_selected: false,
              owner_tref_id: None,
              lost_affinity: pcol.lost_affinity,
              affinity_prov: pcol.affinity_prov,
              collation_prov: pcol.collation_prov,
            })
          None =>
            return Err(
              SqlError::new(
                InvalidIr,
                "missing physical CTE column name for left set-op shared s-string cid \{base_cids[idx]}",
                sspan,
              ),
            )
        }
      }
      cur = StageState::new_from_cte(
        cte_name,
        q_cte,
        next_src,
        Map([]),
        Map([]),
        Map([]),
        Map([]),
        next_deferred,
        [],
        inlined_setop_trefs=cur.inlined_setop_trefs,
        unmat_sstring_source=classify_stage_cte_unmat_sstring(
          cur, base_cids, was_mat, sspan,
        ),
      )
    }
  }
  Ok(cur)
}

///|
/// Return `true` when `expr` resolves through any inlined `ColumnRef` chain directly
/// to a bare `Source` column (no arithmetic, function, or window wrapper).
fn is_bare_source_col_ref(
  expr : @rq.Expr,
  bindings : Map[Int32, ColBinding],
  visiting : Array[Int32],
) -> Bool {
  match expr.kind {
    ColumnRef(cid) =>
      if visiting.contains(cid) {
        false
      } else {
        match bindings.get(cid) {
          Some(Source(_, _)) => true
          Some(Inline(inlined)) => {
            visiting.push(cid)
            let res = is_bare_source_col_ref(inlined, bindings, visiting)
            let _ = visiting.pop()
            res
          }
          Some(InlineWindow(_)) | None => false
        }
      }
    _ => false
  }
}

///|
/// Collect all reserved lowercased column names across `self.query.columns` to guard
/// synthesized internal CTE column names (`_expr_N`) against collisions.
fn Planner::collect_reserved_internal_names(
  self : Planner,
) -> Map[String, Bool] {
  let reserved : Map[String, Bool] = Map([])
  for col_meta in self.query.columns {
    match col_meta.name {
      Some(n) if !n.is_empty() => reserved.set(ascii_to_lower(n), true)
      _ => ()
    }
    match col_meta.origin {
      TableColumn(_, _, cname) if !cname.is_empty() =>
        reserved.set(ascii_to_lower(cname), true)
      _ => ()
    }
  }
  reserved
}

///|
/// Map a closed `right_cids` list from `mapping` onto `mat_r`'s positional CTE columns
/// via `bottom_tref.columns` (supporting arbitrary positional alignment or hand-crafted RQ order).
fn map_closed_right_cids_to_pos_cols(
  bottom_tref : @rq.TableRef,
  mat_r : MaterializedTable,
  right_cids : Array[Int32],
  span : @syntax.Span,
) -> Result[Array[CtePosCol], SqlError] {
  let by_cid : Map[Int32, CtePosCol] = Map([])
  let pos_count = mat_r.pos_cols.length()
  for i in 0..<bottom_tref.columns.length() {
    if i < pos_count {
      let (_, cid) = bottom_tref.columns[i]
      match mat_r.pos_cols[i] {
        Some(pcol) => by_cid.set(cid, pcol)
        None => ()
      }
    }
  }
  let out : Array[CtePosCol] = []
  for rcid in right_cids {
    match by_cid.get(rcid) {
      Some(pcol) => out.push(pcol)
      None =>
        return Err(
          SqlError::new(
            InvalidIr,
            "right-hand set operation column cid \{rcid} is missing from materialized table",
            span,
          ),
        )
    }
  }
  Ok(out)
}

///|
/// Check whether `right_cids` matches `bottom_tref.columns[0..<k]` in exact 1-to-1 order.
fn right_cids_match_tref_identity(
  bottom_tref : @rq.TableRef,
  right_cids : Array[Int32],
) -> Bool {
  if bottom_tref.columns.length() < right_cids.length() {
    return false
  }
  for i in 0..<right_cids.length() {
    let (_, tref_cid) = bottom_tref.columns[i]
    if tref_cid != right_cids[i] {
      return false
    }
  }
  true
}

///|
/// Plan a `Transform::SetOp(kind, bottom_tref, mapping, sspan)` for `Generic` and `Sqlite`.
fn Planner::apply_setop_transform(
  self : Planner,
  stage : StageState,
  kind : @rq.SetOpKind,
  bottom_tref : @rq.TableRef,
  mapping : Array[(Int32, Int32, Int32)],
  explicit_left_shape : Array[Int32]?,
  transforms : Array[@rq.Transform],
  setop_idx : Int32,
  last_idx : Int32,
  is_cte : Bool,
  sspan : @syntax.Span,
) -> Result[SetOpOutcome, SqlError] {
  let op_name = kind.as_str()
  let bottom_decl = match self.require_table_decl(bottom_tref.source, sspan) {
    Ok(d) => d
    Err(e) => return Err(e)
  }
  if bottom_decl.relation.kind is Loop(_, _, _) {
    for pair in bottom_tref.columns {
      let (_, cid) = pair
      match self.validate_setop_origin_acyclic(cid, sspan) {
        Ok(_) => ()
        Err(e) => return Err(e)
      }
    }
  }
  // 1. Validate left shape strictly from `explicit_left_shape` (emitted by resolver when `!top_closed`)
  //    or `mapping`'s `l_cid`s, and right shape strictly from `bottom_decl.relation.columns`
  //    (ignoring on-demand materialized columns appended to `bottom_tref.columns`).
  let left_cids : Array[Int32] = []
  let right_cids : Array[Int32] = []
  let out_cids : Array[Int32] = []
  for triple in mapping {
    let (out_cid, l_cid, r_cid) = triple
    out_cids.push(out_cid)
    left_cids.push(l_cid)
    right_cids.push(r_cid)
  }
  let mut left_wc_count : Int32 = 0
  let mut left_single_count : Int32 = 0
  match explicit_left_shape {
    Some(pre_cids) => {
      for cid in pre_cids {
        if self.is_wildcard_cid(cid) {
          left_wc_count += 1
        } else {
          left_single_count += 1
        }
      }
      if left_wc_count == 0 && left_single_count != mapping.length() {
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "set operation `\{op_name}` left projection count (\{left_single_count}) does not match set-op mapping (\{mapping.length()})",
            sspan,
          ),
        )
      }
    }
    None =>
      for cid in left_cids {
        if self.is_wildcard_cid(cid) {
          left_wc_count += 1
        } else {
          left_single_count += 1
        }
      }
  }
  let left_is_closed = left_wc_count == 0 && left_single_count >= 1
  let left_is_pure_wc = left_wc_count == 1 && left_single_count == 0
  if self.dialect == Glaredb && (kind == Remove || kind == Intersect) {
    return Err(
      SqlError::new(
        UnsupportedFeature,
        "`sql.glaredb` does not support multiset `\{op_name}` yet",
        sspan,
        hint="use a dialect with verified multiset support such as `sql.postgres`, `sql.duckdb`, or `sql.sqlite`",
      ),
    )
  }
  let mut right_wc_count : Int32 = 0
  let mut right_single_count : Int32 = 0
  for rel_col in bottom_decl.relation.columns {
    match rel_col {
      Wildcard => right_wc_count += 1
      Single(_) => right_single_count += 1
    }
  }
  let right_is_closed = right_wc_count == 0 && right_single_count >= 1
  let right_is_pure_wc = right_wc_count == 1 && right_single_count == 0
  if left_is_closed && right_is_closed {
    if right_single_count != mapping.length() {
      return Err(
        SqlError::new(
          UnsupportedFeature,
          "set operation `\{op_name}` requires matching column counts on both sides",
          sspan,
        ),
      )
    }
    for i in 0..<mapping.length() {
      if self.is_wildcard_cid(left_cids[i]) ||
        self.is_wildcard_cid(right_cids[i]) {
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "set operation `\{op_name}` requires closed schemas on both sides without wildcards",
            sspan,
            hint="close both inputs with an explicit `select { ... }`",
          ),
        )
      }
    }
  } else if left_is_pure_wc && right_is_pure_wc {
    if mapping.length() != 1 ||
      !self.is_wildcard_cid(left_cids[0]) ||
      !self.is_wildcard_cid(right_cids[0]) {
      return Err(
        SqlError::new(
          UnsupportedFeature,
          "open-wildcard `\{op_name}` requires plain single-table wildcards on both sides without extra derived columns",
          sspan,
          hint="close both inputs with an explicit `select { ... }`",
        ),
      )
    }
    let left_wc_has_extra = match
      self.resolve_wildcard_tref_id(stage, left_cids[0]) {
      Some(tid) => stage.wildcard_has_extra_cols.contains(tid)
      None => false
    }
    if left_wc_has_extra {
      return Err(
        SqlError::new(
          UnsupportedFeature,
          "open-wildcard `\{op_name}` cannot combine a branch whose CTE projects extra hidden columns alongside `*`",
          sspan,
          hint="close both inputs with an explicit `select { ... }`",
        ),
      )
    }
    if (
        self.dialect == Sqlite ||
        self.dialect == Clickhouse ||
        self.dialect == Bigquery ||
        self.dialect == Mssql ||
        self.dialect == Snowflake ||
        self.dialect == Oracle ||
        self.dialect == Redshift
      ) &&
      (kind == Remove || kind == Intersect) {
      let msg = if self.dialect == Sqlite {
        "SQLite does not support multiset `\{op_name}` on open-wildcard relations"
      } else {
        "`\{self.dialect.as_str()}` does not support multiset `\{op_name}` on open-wildcard relations"
      }
      return Err(
        SqlError::new(
          UnsupportedFeature,
          msg,
          sspan,
          hint="close both inputs with an explicit `select { ... }` so multiset semantics can be preserved",
        ),
      )
    }
    if self.dialect == Duckdb &&
      kind == Intersect &&
      self.policy.intersect_mode == Upstream {
      return Err(
        SqlError::new(
          UnsupportedFeature,
          "`sql.duckdb` does not support `intersect` on open-wildcard relations under `IntersectMode::Upstream`",
          sspan,
          hint="close both inputs with an explicit `select { ... }`, or enable `IntersectMode::BagAll`",
        ),
      )
    }
  } else {
    return Err(
      SqlError::new(
        UnsupportedFeature,
        "set operation `\{op_name}` requires both inputs to be either closed schemas (`select { ... }`) or plain single-table wildcards without extra derived columns",
        sspan,
        hint="close both inputs with an explicit `select { ... }`",
      ),
    )
  }
  let is_open_wildcard = left_is_pure_wc
  // Reject right-hand branch with unconsumed trailing `sort` without `take` (consistent with `join`).
  if self.table_decl_has_trailing_untaken_sort(bottom_decl) {
    return Err(
      SqlError::new(
        UnsupportedFeature,
        "right-hand table of `\{op_name}` has an unconsumed trailing `sort` without `take`",
        sspan,
        hint="pair `sort` with `take` inside the branch or apply `sort` after `\{op_name}`",
      ),
    )
  }
  // 2. Under `IntersectMode::Upstream` (default), `sql.sqlite`, `sql.duckdb`, and `sql.mssql`
  //    follow `prqlc 0.13.14` positional equi-`INNER JOIN` lowering for closed `intersect`
  //    (plain `=`, left-only projection, no DISTINCT). Under `IntersectMode::BagAll`,
  //    fall through to exact multiset `INTERSECT ALL` / window-count lowering.
  if kind == Intersect &&
    self.policy.intersect_mode == Upstream &&
    (self.dialect == Sqlite || self.dialect == Duckdb || self.dialect == Mssql) {
    return self.apply_upstream_join_intersect(
      stage, bottom_tref, bottom_decl, out_cids, left_cids, right_cids, transforms,
      setop_idx, last_idx, is_cte, sspan,
    )
  }
  // 3. Route SQLite closed `remove` / `BagAll intersect` to the unified tagged-stream + `_lid` join-back lowering,
  //    and ClickHouse / BigQuery / MSSQL / Snowflake / Oracle / Redshift to the 2-CTE no-`_lid` window-count lowering.
  if self.dialect == Sqlite && (kind == Remove || kind == Intersect) {
    return self.apply_sqlite_multiset_setop(
      stage, kind, bottom_tref, bottom_decl, out_cids, left_cids, right_cids, transforms,
      setop_idx, last_idx, is_cte, sspan,
    )
  }
  if (
      self.dialect == Clickhouse ||
      self.dialect == Bigquery ||
      self.dialect == Mssql ||
      self.dialect == Snowflake ||
      self.dialect == Oracle ||
      self.dialect == Redshift
    ) &&
    (kind == Remove || kind == Intersect) {
    return self.apply_window_multiset_setop(
      stage, kind, bottom_tref, bottom_decl, out_cids, left_cids, right_cids, transforms,
      setop_idx, last_idx, is_cte, sspan,
    )
  }
  // 4. Plan `Append` (all dialects) and `Remove`/`Intersect` (Generic/Postgres/Mysql/Duckdb/Ansi) via compound SQL.
  self.apply_compound_setop(
    stage, kind, bottom_tref, bottom_decl, out_cids, left_cids, right_cids, is_open_wildcard,
    transforms, setop_idx, last_idx, is_cte, sspan,
  )
}

///|
/// Upstream `prqlc 0.13.14` positional equi-`INNER JOIN` lowering for closed `std.intersect`
/// on `Sqlite`, `Duckdb`, and `Mssql` (`IntersectMode::Upstream`):
/// - Matches columns strictly by position in `mapping` (`left[i] = right[i]`), never by name.
/// - Uses plain SQL `=` (multiplicity `left * right`, NULL != NULL, no `DISTINCT`).
/// - Projects only left columns preserving left output names, order, and SQLite provenance.
/// - Preserves preceding `take`/global-agg/volatile `SString` barriers and CTE budget limits.
fn Planner::apply_upstream_join_intersect(
  self : Planner,
  stage : StageState,
  bottom_tref : @rq.TableRef,
  bottom_decl : @rq.TableDecl,
  out_cids : Array[Int32],
  left_cids : Array[Int32],
  right_cids : Array[Int32],
  transforms : Array[@rq.Transform],
  setop_idx : Int32,
  last_idx : Int32,
  is_cte : Bool,
  sspan : @syntax.Span,
) -> Result[SetOpOutcome, SqlError] {
  let k = out_cids.length()
  let reserved = self.collect_reserved_internal_names()
  // 1. Materialize right branch first and map positional `right_cids` -> physical columns.
  let mat_r = match self.materialize_table_decl(bottom_decl, false, sspan) {
    Ok(m) => m
    Err(e) => return Err(e)
  }
  let r_pcols = match
    map_closed_right_cids_to_pos_cols(bottom_tref, mat_r, right_cids, sspan) {
    Ok(cols) => cols
    Err(e) => return Err(e)
  }
  let left_provs : Array[(SqliteAffinityProv, SqliteCollationProv, Bool)] = []
  for idx in 0..<k {
    left_provs.push(self.stage_col_provenance(stage, left_cids[idx], sspan))
  }
  // 2. Prepare and materialize left branch into its own CTE so preceding `LIMIT`/windows/
  //    self-joins/duplicate aliases never collide with the right branch.
  let stage = match
    self.prepare_closed_left_setop_stage(stage, left_cids, sspan) {
    Ok(s) => s
    Err(e) => return Err(e)
  }
  let (l_sel, l_pcols, _) = match
    self.render_stage_select(
      stage,
      left_cids,
      stage.has_take,
      true,
      false,
      true,
      None,
      sspan,
    ) {
    Ok(t) => t
    Err(e) => return Err(e)
  }
  let l_cte_name = match self.alloc_cte_name(sspan) {
    Ok(n) => n
    Err(e) => return Err(e)
  }
  let q_l_cte = match self.quote_ident(l_cte_name, sspan) {
    Ok(q) => q
    Err(e) => return Err(e)
  }
  let l_mat = self.dialect == Sqlite &&
    self.cte_needs_sqlite_materialized(stage, left_cids, sspan)
  match self.push_cte(l_cte_name, Select(l_sel), l_mat, sspan) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let l_phys_names : Array[String] = []
  let l_q_names : Array[String] = []
  for idx in 0..<k {
    match l_pcols[idx] {
      Some(pcol) => {
        l_phys_names.push(pcol.phys_name)
        let qn = match self.quote_ident(pcol.phys_name, sspan) {
          Ok(q) => q
          Err(e) => return Err(e)
        }
        l_q_names.push(qn)
      }
      None =>
        return Err(
          SqlError::new(
            InvalidIr,
            "missing physical CTE column name for left `intersect` column \{idx}",
            sspan,
          ),
        )
    }
  }
  // 3. On SQLite, pin a branch-local `AS MATERIALIZED` barrier for an unmaterialized right
  //    `SString` source so nested-loop `INNER JOIN` never re-evaluates volatile expressions.
  let mut r_cte_name = mat_r.cte_name
  let r_q_names : Array[String] = []
  if self.dialect == Sqlite && mat_r.unmat_sstring != NoUnmatSString {
    let r_used : Map[String, Bool] = Map([])
    let r_proj_items : Array[SqlSelectItem] = []
    for idx in 0..<k {
      let src_phys = r_pcols[idx].phys_name
      let q_src = match self.quote_ident(src_phys, sspan) {
        Ok(q) => q
        Err(e) => return Err(e)
      }
      let out_phys = if !r_used.contains(ascii_to_lower(src_phys)) {
        r_used.set(ascii_to_lower(src_phys), true)
        src_phys
      } else {
        self.alloc_internal_col_name(r_used, reserved)
      }
      let q_out = match self.quote_ident(out_phys, sspan) {
        Ok(q) => q
        Err(e) => return Err(e)
      }
      if out_phys == src_phys {
        r_proj_items.push(Expr(q_src, None))
      } else {
        r_proj_items.push(Expr(q_src, Some(q_out)))
      }
      r_q_names.push(q_out)
    }
    let q_mat_r = match self.quote_ident(mat_r.cte_name, sspan) {
      Ok(q) => q
      Err(e) => return Err(e)
    }
    let r_mat_cte = match self.alloc_cte_name(sspan) {
      Ok(n) => n
      Err(e) => return Err(e)
    }
    match
      self.push_cte(
        r_mat_cte,
        Select({
          distinct_on: [],
          items: r_proj_items,
          from: Some(q_mat_r),
          joins: [],
          wheres: [],
          group_by: [],
          havings: [],
          qualifies: [],
          order_by: [],
          pagination: NoPagination,
        }),
        true,
        sspan,
      ) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
    r_cte_name = r_mat_cte
  } else {
    for idx in 0..<k {
      let qn = match self.quote_ident(r_pcols[idx].phys_name, sspan) {
        Ok(q) => q
        Err(e) => return Err(e)
      }
      r_q_names.push(qn)
    }
  }
  let q_r_cte = match self.quote_ident(r_cte_name, sspan) {
    Ok(q) => q
    Err(e) => return Err(e)
  }
  // 4. Build positional `ON l.c_i = r.c_i` equi-join predicate (plain `=`, no NULL matching).
  let on_sb = StringBuilder()
  for idx in 0..<k {
    if idx > 0 {
      on_sb.write_string(" AND ")
    }
    on_sb.write_string(q_l_cte)
    on_sb.write_char('.')
    on_sb.write_string(l_q_names[idx])
    on_sb.write_string(" = ")
    on_sb.write_string(q_r_cte)
    on_sb.write_char('.')
    on_sb.write_string(r_q_names[idx])
  }
  let is_terminal_identity = if setop_idx + 1 == last_idx {
    match transforms[last_idx] {
      Select(final_cids) => final_cids == out_cids
      _ => false
    }
  } else {
    false
  }
  let emit_as_cte = !is_terminal_identity || is_cte
  let out_items : Array[SqlSelectItem] = []
  let out_pos_cols : Array[CtePosCol?] = []
  let used_out_names : Map[String, Bool] = Map([])
  for idx in 0..<k {
    let out_meta = match self.require_column_meta(out_cids[idx], sspan) {
      Ok(m) => m
      Err(e) => return Err(e)
    }
    let (l_aff, l_coll, l_lost) = left_provs[idx]
    let expr_sql = q_l_cte + "." + l_q_names[idx]
    if emit_as_cte {
      let desired = match out_meta.name {
        Some(n) if !n.is_empty() && !used_out_names.contains(ascii_to_lower(n)) => {
          used_out_names.set(ascii_to_lower(n), true)
          n
        }
        _ => self.alloc_internal_col_name(used_out_names, reserved)
      }
      let q_out = match self.quote_ident(desired, out_meta.span) {
        Ok(q) => q
        Err(e) => return Err(e)
      }
      if desired == l_phys_names[idx] {
        out_items.push(Expr(expr_sql, None))
      } else {
        out_items.push(Expr(expr_sql, Some(q_out)))
      }
      out_pos_cols.push(
        Some({
          phys_name: desired,
          projected_with_wildcard_same_name: false,
          lost_affinity: l_lost,
          affinity_prov: l_aff,
          collation_prov: l_coll,
        }),
      )
    } else {
      match out_meta.name {
        Some(n) if !n.is_empty() => {
          let q_out = match self.quote_ident(n, out_meta.span) {
            Ok(q) => q
            Err(e) => return Err(e)
          }
          if n == l_phys_names[idx] {
            out_items.push(Expr(expr_sql, None))
          } else {
            out_items.push(Expr(expr_sql, Some(q_out)))
          }
        }
        _ => out_items.push(Expr(expr_sql, None))
      }
      out_pos_cols.push(None)
    }
  }
  let join_sel : SqlSelect = {
    distinct_on: [],
    items: out_items,
    from: Some(q_l_cte),
    joins: [
      {
        side: Inner,
        is_cross: false,
        table_sql: q_r_cte,
        on_sql: on_sb.to_string(),
      },
    ],
    wheres: [],
    group_by: [],
    havings: [],
    qualifies: [],
    order_by: [],
    pagination: NoPagination,
  }
  if is_terminal_identity {
    return Ok(Done(Select(join_sel), out_pos_cols, false, NoUnmatSString))
  }
  let res_cte = match self.alloc_cte_name(sspan) {
    Ok(n) => n
    Err(e) => return Err(e)
  }
  let q_res = match self.quote_ident(res_cte, sspan) {
    Ok(q) => q
    Err(e) => return Err(e)
  }
  match self.push_cte(res_cte, Select(join_sel), false, sspan) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let next_src : Map[Int32, SourceColInfo] = Map([])
  for idx in 0..<k {
    match out_pos_cols[idx] {
      Some(pcol) =>
        next_src.set(out_cids[idx], {
          phys_name: pcol.phys_name,
          table_qualifier: q_res,
          skip_when_wildcard_selected: false,
          owner_tref_id: None,
          lost_affinity: pcol.lost_affinity,
          affinity_prov: pcol.affinity_prov,
          collation_prov: pcol.collation_prov,
        })
      None => ()
    }
  }
  Ok(
    Continue(
      StageState::new_from_cte(
        res_cte,
        q_res,
        next_src,
        Map([]),
        Map([]),
        Map([]),
        Map([]),
        Map([]),
        [],
        inlined_setop_trefs=stage.inlined_setop_trefs,
      ),
    ),
  )
}

///|
/// Exact multiset SQLite lowering for closed `remove` (`EXCEPT ALL`) and `intersect` (`INTERSECT ALL`):
/// 1. Materialize left with `ROW_NUMBER() OVER () AS _lid` (`AS MATERIALIZED`), preserving exact
///    left values, affinities, and collations.
/// 2. Materialize right (pinning branch-local `AS MATERIALIZED` if `has_unmaterialized_sstring` without
///    mutating shared `TableDecl` caches).
/// 3. Emit unified tagged stream (`+col` + optional 0-row per-column collation header preserving SQLite
///    `multiSelectCollSeq` across `Cast`/aliases/pass-throughs).
/// 4. Count right occurrences (`SUM(_side) OVER (PARTITION BY keys)`) and left duplicates
///    (`ROW_NUMBER() OVER (PARTITION BY keys, _side)`).
/// 5. Join back to left by `_lid` to recover original left columns (preserving affinity, collation,
///    64-bit integer precision, and single UDF evaluation).
fn Planner::apply_sqlite_multiset_setop(
  self : Planner,
  stage : StageState,
  kind : @rq.SetOpKind,
  bottom_tref : @rq.TableRef,
  bottom_decl : @rq.TableDecl,
  out_cids : Array[Int32],
  left_cids : Array[Int32],
  right_cids : Array[Int32],
  transforms : Array[@rq.Transform],
  setop_idx : Int32,
  last_idx : Int32,
  is_cte : Bool,
  sspan : @syntax.Span,
) -> Result[SetOpOutcome, SqlError] {
  let op_name = kind.as_str()
  let k = out_cids.length()
  // Plan child right branch FIRST so its CTEs are registered before outer CTE allocation
  // and its positional column collation provenance is available for validation.
  let mat_r = match self.materialize_table_decl(bottom_decl, false, sspan) {
    Ok(m) => m
    Err(e) => return Err(e)
  }
  let r_pcols = match
    map_closed_right_cids_to_pos_cols(bottom_tref, mat_r, right_cids, sspan) {
    Ok(cols) => cols
    Err(e) => return Err(e)
  }
  // Validate per-column SQLite collation precedence before allocating outer CTEs.
  let header_from_right : Array[Bool] = []
  let mut any_header_from_right = false
  let left_provs : Array[(SqliteAffinityProv, SqliteCollationProv, Bool)] = []
  for idx in 0..<k {
    let l_prov = self.stage_col_provenance(stage, left_cids[idx], sspan)
    let (_, l_coll, _) = l_prov
    let r_coll = r_pcols[idx].collation_prov
    left_provs.push(l_prov)
    match (l_coll, r_coll) {
      (HasCollation, _) | (NoCollation, NoCollation) =>
        header_from_right.push(false)
      (NoCollation, HasCollation) => {
        header_from_right.push(true)
        any_header_from_right = true
      }
      (OpaqueSString, NoCollation) => header_from_right.push(false)
      (OpaqueSString, HasCollation)
      | (OpaqueSString, OpaqueSString)
      | (NoCollation, OpaqueSString) =>
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "SQLite multiset `\{op_name}` cannot statically determine collation precedence involving a scalar s-string expression",
            sspan,
            hint="avoid mixing scalar s-strings with table columns in SQLite `remove`/`intersect` keys",
          ),
        )
    }
  }
  let reserved = self.collect_reserved_internal_names()
  // Step 1: Split shared windows / shared `SString` computes, then materialize Left with
  // unique `_lid = ROW_NUMBER() OVER ()` (`AS MATERIALIZED`).
  let stage = match
    self.prepare_closed_left_setop_stage(stage, left_cids, sspan) {
    Ok(s) => s
    Err(e) => return Err(e)
  }
  let left_needs_base_cte = stage.has_take ||
    stage.has_aggregate ||
    !stage.window_computes.is_empty() ||
    self.stage_needs_global_agg_wrapper(stage, left_cids, sspan)
  let mut cur_left = stage
  if left_needs_base_cte {
    let (base_sel, base_pcols, _) = match
      self.render_stage_select(
        stage,
        left_cids,
        stage.has_take,
        true,
        false,
        true,
        None,
        sspan,
      ) {
      Ok(t) => t
      Err(e) => return Err(e)
    }
    let base_cte_name = match self.alloc_cte_name(sspan) {
      Ok(n) => n
      Err(e) => return Err(e)
    }
    let q_base = match self.quote_ident(base_cte_name, sspan) {
      Ok(q) => q
      Err(e) => return Err(e)
    }
    let base_mat = self.cte_needs_sqlite_materialized(stage, left_cids, sspan)
    match self.push_cte(base_cte_name, Select(base_sel), base_mat, sspan) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
    let next_src : Map[Int32, SourceColInfo] = Map([])
    for idx in 0..<k {
      match base_pcols[idx] {
        Some(pcol) =>
          next_src.set(left_cids[idx], {
            phys_name: pcol.phys_name,
            table_qualifier: q_base,
            skip_when_wildcard_selected: false,
            owner_tref_id: None,
            lost_affinity: pcol.lost_affinity,
            affinity_prov: pcol.affinity_prov,
            collation_prov: pcol.collation_prov,
          })
        None =>
          return Err(
            SqlError::new(
              InvalidIr,
              "missing physical CTE column name for left set-op cid \{left_cids[idx]}",
              sspan,
            ),
          )
      }
    }
    cur_left = StageState::new_from_cte(
      base_cte_name,
      q_base,
      next_src,
      Map([]),
      Map([]),
      Map([]),
      Map([]),
      Map([]),
      [],
      inlined_setop_trefs=stage.inlined_setop_trefs,
      unmat_sstring_source=classify_stage_cte_unmat_sstring(
        stage, left_cids, base_mat, sspan,
      ),
    )
  }
  let lid_synth_cid = self.alloc_synth_cid()
  let (l_num_sel, l_num_pcols, lid_phys_opt) = match
    self.render_stage_select(
      cur_left,
      left_cids,
      false,
      true,
      false,
      false,
      Some(("ROW_NUMBER() OVER ()", lid_synth_cid)),
      sspan,
    ) {
    Ok(t) => t
    Err(e) => return Err(e)
  }
  let lid_phys = match lid_phys_opt {
    Some(p) => p
    None =>
      return Err(
        SqlError::new(
          InvalidIr,
          "missing physical CTE column name for SQLite set-op row id",
          sspan,
        ),
      )
  }
  let l_num_cte = match self.alloc_cte_name(sspan) {
    Ok(n) => n
    Err(e) => return Err(e)
  }
  let q_l_num = match self.quote_ident(l_num_cte, sspan) {
    Ok(q) => q
    Err(e) => return Err(e)
  }
  match self.push_cte(l_num_cte, Select(l_num_sel), true, sspan) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let l_phys_names : Array[String] = []
  let l_q_names : Array[String] = []
  let used_internal : Map[String, Bool] = Map([])
  used_internal.set(ascii_to_lower(lid_phys), true)
  for idx in 0..<k {
    match l_num_pcols[idx] {
      Some(pcol) => {
        l_phys_names.push(pcol.phys_name)
        used_internal.set(ascii_to_lower(pcol.phys_name), true)
        let qn = match self.quote_ident(pcol.phys_name, sspan) {
          Ok(q) => q
          Err(e) => return Err(e)
        }
        l_q_names.push(qn)
      }
      None =>
        return Err(
          SqlError::new(
            InvalidIr,
            "missing physical CTE column name for numbered left set-op column \{idx}",
            sspan,
          ),
        )
    }
  }
  // Step 2: Pin branch-local `AS MATERIALIZED` on right if `mat_r.unmat_sstring != NoUnmatSString`
  // (never mutating shared `mat_r` in cache).
  let mut r_cte_name = mat_r.cte_name
  let r_phys_names : Array[String] = []
  let r_q_names : Array[String] = []
  if mat_r.unmat_sstring != NoUnmatSString {
    let r_used : Map[String, Bool] = Map([])
    let r_proj_items : Array[SqlSelectItem] = []
    for idx in 0..<k {
      let src_phys = r_pcols[idx].phys_name
      let q_src = match self.quote_ident(src_phys, sspan) {
        Ok(q) => q
        Err(e) => return Err(e)
      }
      let out_phys = if !r_used.contains(ascii_to_lower(src_phys)) {
        r_used.set(ascii_to_lower(src_phys), true)
        src_phys
      } else {
        self.alloc_internal_col_name(r_used, reserved)
      }
      let q_out = match self.quote_ident(out_phys, sspan) {
        Ok(q) => q
        Err(e) => return Err(e)
      }
      if out_phys == src_phys {
        r_proj_items.push(Expr(q_src, None))
      } else {
        r_proj_items.push(Expr(q_src, Some(q_out)))
      }
      r_phys_names.push(out_phys)
      r_q_names.push(q_out)
      used_internal.set(ascii_to_lower(out_phys), true)
    }
    let q_mat_r = match self.quote_ident(mat_r.cte_name, sspan) {
      Ok(q) => q
      Err(e) => return Err(e)
    }
    let r_mat_cte = match self.alloc_cte_name(sspan) {
      Ok(n) => n
      Err(e) => return Err(e)
    }
    match
      self.push_cte(
        r_mat_cte,
        Select({
          distinct_on: [],
          items: r_proj_items,
          from: Some(q_mat_r),
          joins: [],
          wheres: [],
          group_by: [],
          havings: [],
          qualifies: [],
          order_by: [],
          pagination: NoPagination,
        }),
        true,
        sspan,
      ) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
    r_cte_name = r_mat_cte
  } else {
    for idx in 0..<k {
      let p = r_pcols[idx].phys_name
      r_phys_names.push(p)
      used_internal.set(ascii_to_lower(p), true)
      let qn = match self.quote_ident(p, sspan) {
        Ok(q) => q
        Err(e) => return Err(e)
      }
      r_q_names.push(qn)
    }
  }
  let q_r_cte = match self.quote_ident(r_cte_name, sspan) {
    Ok(q) => q
    Err(e) => return Err(e)
  }
  let q_lid = match self.quote_ident(lid_phys, sspan) {
    Ok(q) => q
    Err(e) => return Err(e)
  }
  let side_phys = self.alloc_internal_col_name(used_internal, reserved)
  let rcnt_phys = self.alloc_internal_col_name(used_internal, reserved)
  let lrn_phys = self.alloc_internal_col_name(used_internal, reserved)
  let q_side = match self.quote_ident(side_phys, sspan) {
    Ok(q) => q
    Err(e) => return Err(e)
  }
  let q_rcnt = match self.quote_ident(rcnt_phys, sspan) {
    Ok(q) => q
    Err(e) => return Err(e)
  }
  let q_lrn = match self.quote_ident(lrn_phys, sspan) {
    Ok(q) => q
    Err(e) => return Err(e)
  }
  // Step 3: Emit unified tagged stream CTE `table_tagged` (`+col` + optional 0-row collation header).
  let left_arm_items : Array[SqlSelectItem] = []
  let right_arm_items : Array[SqlSelectItem] = []
  for idx in 0..<k {
    left_arm_items.push(Expr("+(" + l_q_names[idx] + ")", Some(l_q_names[idx])))
    right_arm_items.push(
      Expr("+(" + r_q_names[idx] + ")", Some(l_q_names[idx])),
    )
  }
  left_arm_items.push(Expr("0", Some(q_side)))
  left_arm_items.push(Expr(q_lid, None))
  right_arm_items.push(Expr("1", Some(q_side)))
  right_arm_items.push(Expr("NULL", Some(q_lid)))
  let left_arm : SqlSelect = {
    distinct_on: [],
    items: left_arm_items,
    from: Some(q_l_num),
    joins: [],
    wheres: [],
    group_by: [],
    havings: [],
    qualifies: [],
    order_by: [],
    pagination: NoPagination,
  }
  let right_arm : SqlSelect = {
    distinct_on: [],
    items: right_arm_items,
    from: Some(q_r_cte),
    joins: [],
    wheres: [],
    group_by: [],
    havings: [],
    qualifies: [],
    order_by: [],
    pagination: NoPagination,
  }
  let tagged_body : SqlBody = if any_header_from_right {
    let mut need_left_hdr = false
    for is_r in header_from_right {
      if !is_r {
        need_left_hdr = true
        break
      }
    }
    let hdr_from = if need_left_hdr {
      q_l_num + ", " + q_r_cte
    } else {
      q_r_cte
    }
    let hdr_items : Array[SqlSelectItem] = []
    for idx in 0..<k {
      let col_expr = if header_from_right[idx] {
        "+(" + q_r_cte + "." + r_q_names[idx] + ")"
      } else {
        "+(" + q_l_num + "." + l_q_names[idx] + ")"
      }
      hdr_items.push(Expr(col_expr, Some(l_q_names[idx])))
    }
    hdr_items.push(Expr("2", Some(q_side)))
    hdr_items.push(Expr("NULL", Some(q_lid)))
    let hdr_arm : SqlSelect = {
      distinct_on: [],
      items: hdr_items,
      from: Some(hdr_from),
      joins: [],
      wheres: ["0"],
      group_by: [],
      havings: [],
      qualifies: [],
      order_by: [],
      pagination: NoPagination,
    }
    Compound(
      hdr_arm,
      [(UnionAll, left_arm), (UnionAll, right_arm)],
      [],
      NoPagination,
    )
  } else {
    Compound(left_arm, [(UnionAll, right_arm)], [], NoPagination)
  }
  let tagged_cte = match self.alloc_cte_name(sspan) {
    Ok(n) => n
    Err(e) => return Err(e)
  }
  let q_tagged = match self.quote_ident(tagged_cte, sspan) {
    Ok(q) => q
    Err(e) => return Err(e)
  }
  match self.push_cte(tagged_cte, tagged_body, false, sspan) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  // Step 4: Emit `table_counted` computing `SUM(_side) OVER (PARTITION BY keys)` and
  //         `ROW_NUMBER() OVER (PARTITION BY keys, _side)`.
  let part_sb = StringBuilder()
  for idx in 0..<k {
    if idx > 0 {
      part_sb.write_string(", ")
    }
    part_sb.write_string(l_q_names[idx])
  }
  let part_keys = part_sb.to_string()
  let counted_items : Array[SqlSelectItem] = [
    Expr(q_lid, None),
    Expr(q_side, None),
    Expr(
      "SUM(" + q_side + ") OVER (PARTITION BY " + part_keys + ")",
      Some(q_rcnt),
    ),
    Expr(
      "ROW_NUMBER() OVER (PARTITION BY " + part_keys + ", " + q_side + ")",
      Some(q_lrn),
    ),
  ]
  let counted_cte = match self.alloc_cte_name(sspan) {
    Ok(n) => n
    Err(e) => return Err(e)
  }
  let q_counted = match self.quote_ident(counted_cte, sspan) {
    Ok(q) => q
    Err(e) => return Err(e)
  }
  match
    self.push_cte(
      counted_cte,
      Select({
        distinct_on: [],
        items: counted_items,
        from: Some(q_tagged),
        joins: [],
        wheres: [],
        group_by: [],
        havings: [],
        qualifies: [],
        order_by: [],
        pagination: NoPagination,
      }),
      false,
      sspan,
    ) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  // Step 5: Join back to `table_l_num` on `_lid` recovering original left columns, affinities, and collations.
  let cmp_op = match kind {
    Remove => " > "
    Intersect => " <= "
    Append => " > "
  }
  let join_back_wheres : Array[String] = [
    q_counted + "." + q_side + " = 0",
    q_counted + "." + q_lrn + cmp_op + q_counted + "." + q_rcnt,
  ]
  let is_terminal_identity = if setop_idx + 1 == last_idx {
    match transforms[last_idx] {
      Select(final_cids) => final_cids == out_cids
      _ => false
    }
  } else {
    false
  }
  let emit_as_cte = !is_terminal_identity || is_cte
  let out_items : Array[SqlSelectItem] = []
  let out_pos_cols : Array[CtePosCol?] = []
  let used_out_names : Map[String, Bool] = Map([])
  for idx in 0..<k {
    let out_meta = match self.require_column_meta(out_cids[idx], sspan) {
      Ok(m) => m
      Err(e) => return Err(e)
    }
    let (l_aff, l_coll, l_lost) = left_provs[idx]
    let expr_sql = q_l_num + "." + l_q_names[idx]
    if emit_as_cte {
      let desired = match out_meta.name {
        Some(n) if !n.is_empty() && !used_out_names.contains(ascii_to_lower(n)) => {
          used_out_names.set(ascii_to_lower(n), true)
          n
        }
        _ => self.alloc_internal_col_name(used_out_names, reserved)
      }
      let q_out = match self.quote_ident(desired, out_meta.span) {
        Ok(q) => q
        Err(e) => return Err(e)
      }
      if desired == l_phys_names[idx] {
        out_items.push(Expr(expr_sql, None))
      } else {
        out_items.push(Expr(expr_sql, Some(q_out)))
      }
      out_pos_cols.push(
        Some({
          phys_name: desired,
          projected_with_wildcard_same_name: false,
          lost_affinity: l_lost,
          affinity_prov: l_aff,
          collation_prov: l_coll,
        }),
      )
    } else {
      match out_meta.name {
        Some(n) if !n.is_empty() => {
          let q_out = match self.quote_ident(n, out_meta.span) {
            Ok(q) => q
            Err(e) => return Err(e)
          }
          if n == l_phys_names[idx] {
            out_items.push(Expr(expr_sql, None))
          } else {
            out_items.push(Expr(expr_sql, Some(q_out)))
          }
        }
        _ => out_items.push(Expr(expr_sql, None))
      }
      out_pos_cols.push(None)
    }
  }
  let join_back_sel : SqlSelect = {
    distinct_on: [],
    items: out_items,
    from: Some(q_l_num),
    joins: [
      {
        side: Inner,
        is_cross: false,
        table_sql: q_counted,
        on_sql: q_l_num + "." + q_lid + " = " + q_counted + "." + q_lid,
      },
    ],
    wheres: join_back_wheres,
    group_by: [],
    havings: [],
    qualifies: [],
    order_by: [],
    pagination: NoPagination,
  }
  if is_terminal_identity {
    return Ok(Done(Select(join_back_sel), out_pos_cols, false, NoUnmatSString))
  }
  let res_cte = match self.alloc_cte_name(sspan) {
    Ok(n) => n
    Err(e) => return Err(e)
  }
  let q_res = match self.quote_ident(res_cte, sspan) {
    Ok(q) => q
    Err(e) => return Err(e)
  }
  match self.push_cte(res_cte, Select(join_back_sel), false, sspan) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let next_src : Map[Int32, SourceColInfo] = Map([])
  for idx in 0..<k {
    match out_pos_cols[idx] {
      Some(pcol) =>
        next_src.set(out_cids[idx], {
          phys_name: pcol.phys_name,
          table_qualifier: q_res,
          skip_when_wildcard_selected: false,
          owner_tref_id: None,
          lost_affinity: pcol.lost_affinity,
          affinity_prov: pcol.affinity_prov,
          collation_prov: pcol.collation_prov,
        })
      None => ()
    }
  }
  Ok(
    Continue(
      StageState::new_from_cte(
        res_cte,
        q_res,
        next_src,
        Map([]),
        Map([]),
        Map([]),
        Map([]),
        Map([]),
        [],
        inlined_setop_trefs=stage.inlined_setop_trefs,
      ),
    ),
  )
}

///|
/// Exact 2-CTE no-`_lid` multiset lowering for closed `remove` (`EXCEPT ALL`) and
/// `intersect` (`INTERSECT ALL`) on distributed/non-materializing CTE dialects
/// (`Clickhouse` and `Bigquery`), where scanning a `_lid`-numbered CTE twice would
/// produce mismatched row numbers across parallel scans:
/// 1. `table_0` (tagged): `SELECT c1..ck, 0 AS _expr_0 FROM <left> UNION ALL SELECT r1..rk, 1 AS _expr_0 FROM <right>`
///    (pre-wrapping left/right in a CTE only when the branch has `LIMIT`, `QUALIFY`, global-agg guard, or compound body).
/// 2. `table_1` (counted): `SELECT c1..ck, _expr_0, SUM(_expr_0) OVER (PARTITION BY c1..ck) AS _expr_1, ROW_NUMBER() OVER (PARTITION BY c1..ck, _expr_0 ORDER BY _expr_0) AS _expr_2 FROM table_0`.
/// 3. Outer query: `SELECT c1..ck FROM table_1 WHERE _expr_0 = 0 AND _expr_2 > _expr_1` (or `<=` for `Intersect`).
fn Planner::apply_window_multiset_setop(
  self : Planner,
  stage : StageState,
  kind : @rq.SetOpKind,
  bottom_tref : @rq.TableRef,
  bottom_decl : @rq.TableDecl,
  out_cids : Array[Int32],
  left_cids : Array[Int32],
  right_cids : Array[Int32],
  transforms : Array[@rq.Transform],
  setop_idx : Int32,
  last_idx : Int32,
  is_cte : Bool,
  sspan : @syntax.Span,
) -> Result[SetOpOutcome, SqlError] {
  let k = out_cids.length()
  let reserved = self.collect_reserved_internal_names()
  // 1. Prepare and render LEFT branch (pre-wrapping in a CTE only if LIMIT/QUALIFY/DISTINCT ON/global-agg requires isolation).
  let stage = match
    self.prepare_closed_left_setop_stage(stage, left_cids, sspan) {
    Ok(s) => s
    Err(e) => return Err(e)
  }
  let left_needs_cte = stage.has_take ||
    !stage.distinct_on.is_empty() ||
    !stage.qualifies.is_empty() ||
    self.stage_needs_global_agg_wrapper(stage, left_cids, sspan)
  let left_sel_raw : SqlSelect = if left_needs_cte {
    let (l_cte_sel, l_pcols, _) = match
      self.render_stage_select(
        stage,
        left_cids,
        stage.has_take,
        true,
        false,
        true,
        None,
        sspan,
      ) {
      Ok(t) => t
      Err(e) => return Err(e)
    }
    let l_cte_name = match self.alloc_cte_name(sspan) {
      Ok(n) => n
      Err(e) => return Err(e)
    }
    let q_l_cte = match self.quote_ident(l_cte_name, sspan) {
      Ok(q) => q
      Err(e) => return Err(e)
    }
    match self.push_cte(l_cte_name, Select(l_cte_sel), false, sspan) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
    let items : Array[SqlSelectItem] = []
    for idx in 0..<k {
      match l_pcols[idx] {
        Some(pcol) => {
          let q_p = match self.quote_ident(pcol.phys_name, sspan) {
            Ok(q) => q
            Err(e) => return Err(e)
          }
          items.push(Expr(q_p, None))
        }
        None =>
          return Err(
            SqlError::new(
              InvalidIr,
              "missing physical CTE column name for left set-op column \{idx}",
              sspan,
            ),
          )
      }
    }
    {
      distinct_on: [],
      items,
      from: Some(q_l_cte),
      joins: [],
      wheres: [],
      group_by: [],
      havings: [],
      qualifies: [],
      order_by: [],
      pagination: NoPagination,
    }
  } else {
    let (sel, _, _) = match
      self.render_stage_select(
        stage,
        left_cids,
        false,
        false,
        false,
        false,
        None,
        sspan,
      ) {
      Ok(t) => t
      Err(e) => return Err(e)
    }
    sel
  }
  // 2. Render RIGHT branch (direct SELECT when simple; CTE only when LIMIT/ORDER BY/QUALIFY/compound/named-let requires it).
  let right_sel_raw : SqlSelect = match bottom_decl.relation.kind {
    ExternRef(parts) => {
      let q_path = match
        self.quote_table_path(parts, bottom_decl.relation.span) {
        Ok(q) => q
        Err(e) => return Err(e)
      }
      for rel_col in bottom_decl.relation.columns {
        match rel_col {
          Single(Some(cname)) if !cname.is_empty() => ()
          _ =>
            return Err(
              SqlError::new(
                InvalidIr,
                "closed external table column must have a non-empty name",
                bottom_decl.relation.span,
              ),
            )
        }
      }
      let cid_to_col : Map[Int32, String] = Map([])
      for pair in bottom_tref.columns {
        match pair {
          (Single(Some(cname)), cid) if !cname.is_empty() =>
            cid_to_col.set(cid, cname)
          _ => ()
        }
      }
      let r_items : Array[SqlSelectItem] = []
      for idx in 0..<k {
        let rcid = right_cids[idx]
        let cname = match cid_to_col.get(rcid) {
          Some(c) => c
          None =>
            return Err(
              SqlError::new(
                InvalidIr,
                "closed right-hand external table column cid \{rcid} is missing a column name",
                sspan,
              ),
            )
        }
        let q_col = match self.quote_ident(cname, bottom_decl.relation.span) {
          Ok(q) => q
          Err(e) => return Err(e)
        }
        r_items.push(Expr(q_col, None))
      }
      {
        distinct_on: [],
        items: r_items,
        from: Some(q_path),
        joins: [],
        wheres: [],
        group_by: [],
        havings: [],
        qualifies: [],
        order_by: [],
        pagination: NoPagination,
      }
    }
    Pipeline(inner_trs) if bottom_decl.name is None &&
      right_cids_match_tref_identity(bottom_tref, right_cids) => {
      if self.active_table_decls.contains(bottom_decl.id) {
        return Err(
          SqlError::new(
            InvalidIr,
            "cyclic table declaration dependency detected for table id \{bottom_decl.id}",
            sspan,
          ),
        )
      }
      self.active_table_decls.push(bottom_decl.id)
      let plan_res = self.plan_pipeline(
        inner_trs,
        bottom_decl.relation.span,
        true,
        false,
      )
      let _ = self.active_table_decls.pop()
      let (r_body, r_pcols, _, _, _) = match plan_res {
        Ok(q) => q
        Err(e) => return Err(e)
      }
      if r_pcols.length() < k {
        return Err(
          SqlError::new(
            InvalidIr,
            "right-hand set-op pipeline returned \{r_pcols.length()} column(s), expected \{k}",
            sspan,
          ),
        )
      }
      match r_body {
        Select(rsel) if rsel.pagination is NoPagination &&
          rsel.order_by.is_empty() &&
          rsel.distinct_on.is_empty() &&
          rsel.qualifies.is_empty() => rsel
        _ => {
          let r_cte_name = match self.alloc_cte_name(sspan) {
            Ok(n) => n
            Err(e) => return Err(e)
          }
          let q_r_cte = match self.quote_ident(r_cte_name, sspan) {
            Ok(q) => q
            Err(e) => return Err(e)
          }
          match self.push_cte(r_cte_name, r_body, false, sspan) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
          let items : Array[SqlSelectItem] = []
          for idx in 0..<k {
            match r_pcols[idx] {
              Some(pcol) => {
                let q_p = match self.quote_ident(pcol.phys_name, sspan) {
                  Ok(q) => q
                  Err(e) => return Err(e)
                }
                items.push(Expr(q_p, None))
              }
              None =>
                return Err(
                  SqlError::new(
                    InvalidIr,
                    "missing physical CTE column name for right set-op column \{idx}",
                    sspan,
                  ),
                )
            }
          }
          {
            distinct_on: [],
            items,
            from: Some(q_r_cte),
            joins: [],
            wheres: [],
            group_by: [],
            havings: [],
            qualifies: [],
            order_by: [],
            pagination: NoPagination,
          }
        }
      }
    }
    _ => {
      let mat_r = match self.materialize_table_decl(bottom_decl, false, sspan) {
        Ok(m) => m
        Err(e) => return Err(e)
      }
      let q_r_cte = match self.quote_ident(mat_r.cte_name, sspan) {
        Ok(q) => q
        Err(e) => return Err(e)
      }
      let r_pcols = match
        map_closed_right_cids_to_pos_cols(bottom_tref, mat_r, right_cids, sspan) {
        Ok(cols) => cols
        Err(e) => return Err(e)
      }
      let items : Array[SqlSelectItem] = []
      for idx in 0..<k {
        let q_p = match self.quote_ident(r_pcols[idx].phys_name, sspan) {
          Ok(q) => q
          Err(e) => return Err(e)
        }
        items.push(Expr(q_p, None))
      }
      {
        distinct_on: [],
        items,
        from: Some(q_r_cte),
        joins: [],
        wheres: [],
        group_by: [],
        havings: [],
        qualifies: [],
        order_by: [],
        pagination: NoPagination,
      }
    }
  }
  if left_sel_raw.items.length() != k || right_sel_raw.items.length() != k {
    return Err(
      SqlError::new(
        InvalidIr,
        "set-op branch projection length mismatch (expected \{k} columns)",
        sspan,
      ),
    )
  }
  // 3. Allocate unique column names for the k output columns + 3 internal window-count columns.
  let used_names : Map[String, Bool] = Map([])
  let phys_names : Array[String] = []
  let q_phys_names : Array[String] = []
  let out_metas : Array[@rq.ColumnMeta] = []
  for idx in 0..<k {
    let out_meta = match self.require_column_meta(out_cids[idx], sspan) {
      Ok(m) => m
      Err(e) => return Err(e)
    }
    out_metas.push(out_meta)
    let phys = match out_meta.name {
      Some(n) if !n.is_empty() && !used_names.contains(ascii_to_lower(n)) => {
        used_names.set(ascii_to_lower(n), true)
        n
      }
      _ => self.alloc_internal_col_name(used_names, reserved)
    }
    let q_phys = match self.quote_ident(phys, out_meta.span) {
      Ok(q) => q
      Err(e) => return Err(e)
    }
    phys_names.push(phys)
    q_phys_names.push(q_phys)
  }
  let side_phys = self.alloc_internal_col_name(used_names, reserved)
  let q_side = match self.quote_ident(side_phys, sspan) {
    Ok(q) => q
    Err(e) => return Err(e)
  }
  let rcnt_phys = self.alloc_internal_col_name(used_names, reserved)
  let q_rcnt = match self.quote_ident(rcnt_phys, sspan) {
    Ok(q) => q
    Err(e) => return Err(e)
  }
  let lrn_phys = self.alloc_internal_col_name(used_names, reserved)
  let q_lrn = match self.quote_ident(lrn_phys, sspan) {
    Ok(q) => q
    Err(e) => return Err(e)
  }
  // 4. CTE 1 (`table_0`): tagged UNION ALL stream (left = 0, right = 1).
  let tagged_left_items : Array[SqlSelectItem] = []
  let tagged_right_items : Array[SqlSelectItem] = []
  for idx in 0..<k {
    let q_phys = q_phys_names[idx]
    let l_item = match left_sel_raw.items[idx] {
      Expr(expr_sql, _) =>
        if expr_sql == q_phys {
          Expr(expr_sql, None)
        } else {
          Expr(expr_sql, Some(q_phys))
        }
      other => other
    }
    tagged_left_items.push(l_item)
    tagged_right_items.push(right_sel_raw.items[idx])
  }
  tagged_left_items.push(Expr("0", Some(q_side)))
  tagged_right_items.push(Expr("1", Some(q_side)))
  let tagged_cte = match self.alloc_cte_name(sspan) {
    Ok(n) => n
    Err(e) => return Err(e)
  }
  let q_tagged = match self.quote_ident(tagged_cte, sspan) {
    Ok(q) => q
    Err(e) => return Err(e)
  }
  match
    self.push_cte(
      tagged_cte,
      Compound(
        { ..left_sel_raw, items: tagged_left_items, },
        [(UnionAll, { ..right_sel_raw, items: tagged_right_items, })],
        [],
        NoPagination,
      ),
      false,
      sspan,
    ) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  // 5. Dialect-specific multiset counting:
  //    - `Bigquery`: Scan `table_0` STRICTLY ONCE via `GROUP BY c1..ck` (supports `FLOAT64`,
  //      `NULL`, `NaN`, `STRUCT`, and `ARRAY` without `PARTITION BY` or `IS NOT DISTINCT FROM`,
  //      and never re-evaluates volatile left expressions like `GENERATE_UUID()`), filter to
  //      positive multiplicity via `HAVING`, and expand rows using 2-level correlated
  //      `CROSS JOIN UNNEST(GENERATE_ARRAY(...))` (avoiding the 1,048,575 array limit).
  //    - `Clickhouse`: ClickHouse natively supports `PARTITION BY Float64`, so compute
  //      `SUM(_side) OVER (PARTITION BY c1..ck)` and `ROW_NUMBER() OVER (PARTITION BY c1..ck, _side ORDER BY _side)`.
  let is_terminal_identity = if setop_idx + 1 == last_idx {
    match transforms[last_idx] {
      Select(final_cids) => final_cids == out_cids
      _ => false
    }
  } else {
    false
  }
  if self.dialect == Bigquery {
    let q_cnt = q_rcnt
    let q_chunk = q_lrn
    let idx_phys = self.alloc_internal_col_name(used_names, reserved)
    let q_idx = match self.quote_ident(idx_phys, sspan) {
      Ok(q) => q
      Err(e) => return Err(e)
    }
    let cnt_expr = match kind {
      Remove | Append => "SUM(CASE WHEN " + q_side + " = 0 THEN 1 ELSE -1 END)"
      Intersect =>
        "LEAST(SUM(CASE WHEN " +
        q_side +
        " = 0 THEN 1 ELSE 0 END), SUM(CASE WHEN " +
        q_side +
        " = 1 THEN 1 ELSE 0 END))"
    }
    let group_items : Array[SqlSelectItem] = []
    let group_by_cols : Array[String] = []
    for idx in 0..<k {
      group_items.push(Expr(q_phys_names[idx], None))
      group_by_cols.push(q_phys_names[idx])
    }
    group_items.push(Expr(cnt_expr, Some(q_cnt)))
    let grouped_cte = match self.alloc_cte_name(sspan) {
      Ok(n) => n
      Err(e) => return Err(e)
    }
    let q_grouped = match self.quote_ident(grouped_cte, sspan) {
      Ok(q) => q
      Err(e) => return Err(e)
    }
    match
      self.push_cte(
        grouped_cte,
        Select({
          distinct_on: [],
          items: group_items,
          from: Some(q_tagged),
          joins: [],
          wheres: [],
          group_by: group_by_cols,
          havings: [cnt_expr + " > 0"],
          qualifies: [],
          order_by: [],
          pagination: NoPagination,
        }),
        false,
        sspan,
      ) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
    let emit_as_cte = !is_terminal_identity || is_cte
    let out_items : Array[SqlSelectItem] = []
    let out_pos_cols : Array[CtePosCol?] = []
    for idx in 0..<k {
      let out_meta = out_metas[idx]
      let q_phys = q_phys_names[idx]
      if emit_as_cte {
        out_items.push(Expr(q_phys, None))
        out_pos_cols.push(
          Some({
            phys_name: phys_names[idx],
            projected_with_wildcard_same_name: false,
            lost_affinity: false,
            affinity_prov: Unknown,
            collation_prov: NoCollation,
          }),
        )
      } else {
        match out_meta.name {
          Some(n) if !n.is_empty() && n != phys_names[idx] => {
            let q_out = match self.quote_ident(n, out_meta.span) {
              Ok(q) => q
              Err(e) => return Err(e)
            }
            out_items.push(Expr(q_phys, Some(q_out)))
          }
          _ => out_items.push(Expr(q_phys, None))
        }
        out_pos_cols.push(None)
      }
    }
    let chunk_unnest = "UNNEST(GENERATE_ARRAY(0, DIV(" +
      q_cnt +
      " - 1, 1000000))) AS " +
      q_chunk
    let elem_unnest = "UNNEST(GENERATE_ARRAY(1, LEAST(1000000, " +
      q_cnt +
      " - " +
      q_chunk +
      " * 1000000))) AS " +
      q_idx
    let bq_outer_sel : SqlSelect = {
      distinct_on: [],
      items: out_items,
      from: Some(q_grouped),
      joins: [
        { side: Inner, is_cross: true, table_sql: chunk_unnest, on_sql: "", },
        { side: Inner, is_cross: true, table_sql: elem_unnest, on_sql: "", },
      ],
      wheres: [],
      group_by: [],
      havings: [],
      qualifies: [],
      order_by: [],
      pagination: NoPagination,
    }
    if is_terminal_identity {
      return Ok(Done(Select(bq_outer_sel), out_pos_cols, false, NoUnmatSString))
    }
    let res_cte = match self.alloc_cte_name(sspan) {
      Ok(n) => n
      Err(e) => return Err(e)
    }
    let q_res = match self.quote_ident(res_cte, sspan) {
      Ok(q) => q
      Err(e) => return Err(e)
    }
    match self.push_cte(res_cte, Select(bq_outer_sel), false, sspan) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
    let next_src : Map[Int32, SourceColInfo] = Map([])
    for idx in 0..<k {
      next_src.set(out_cids[idx], {
        phys_name: phys_names[idx],
        table_qualifier: q_res,
        skip_when_wildcard_selected: false,
        owner_tref_id: None,
        lost_affinity: false,
        affinity_prov: Unknown,
        collation_prov: NoCollation,
      })
    }
    return Ok(
      Continue(
        StageState::new_from_cte(
          res_cte,
          q_res,
          next_src,
          Map([]),
          Map([]),
          Map([]),
          Map([]),
          Map([]),
          [],
          inlined_setop_trefs=stage.inlined_setop_trefs,
        ),
      ),
    )
  }
  // ClickHouse: CTE 2 (`table_1`) computes per-key right count + per-(key, side) row number.
  let pk_sb = StringBuilder()
  for idx in 0..<k {
    if idx > 0 {
      pk_sb.write_string(", ")
    }
    pk_sb.write_string(q_phys_names[idx])
  }
  let part_keys_sql = pk_sb.to_string()
  let counted_items : Array[SqlSelectItem] = []
  for idx in 0..<k {
    counted_items.push(Expr(q_phys_names[idx], None))
  }
  counted_items.push(Expr(q_side, None))
  let sum_side_arg = if self.dialect == Mssql {
    "CAST(" + q_side + " AS BIGINT)"
  } else {
    q_side
  }
  counted_items.push(
    Expr(
      "SUM(" + sum_side_arg + ") OVER (PARTITION BY " + part_keys_sql + ")",
      Some(q_rcnt),
    ),
  )
  counted_items.push(
    Expr(
      "ROW_NUMBER() OVER (PARTITION BY " +
      part_keys_sql +
      ", " +
      q_side +
      " ORDER BY " +
      q_side +
      ")",
      Some(q_lrn),
    ),
  )
  let counted_cte = match self.alloc_cte_name(sspan) {
    Ok(n) => n
    Err(e) => return Err(e)
  }
  let q_counted = match self.quote_ident(counted_cte, sspan) {
    Ok(q) => q
    Err(e) => return Err(e)
  }
  match
    self.push_cte(
      counted_cte,
      Select({
        distinct_on: [],
        items: counted_items,
        from: Some(q_tagged),
        joins: [],
        wheres: [],
        group_by: [],
        havings: [],
        qualifies: [],
        order_by: [],
        pagination: NoPagination,
      }),
      false,
      sspan,
    ) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  // 6. Emit direct outer SELECT when terminal identity, or continue stage reading FROM `counted_cte`.
  if is_terminal_identity {
    let cmp_op = match kind {
      Remove => " > "
      Intersect => " <= "
      Append => " > "
    }
    let out_items : Array[SqlSelectItem] = []
    let out_pos_cols : Array[CtePosCol?] = []
    for idx in 0..<k {
      let out_meta = out_metas[idx]
      let q_phys = q_phys_names[idx]
      if is_cte {
        out_items.push(Expr(q_phys, None))
        out_pos_cols.push(
          Some({
            phys_name: phys_names[idx],
            projected_with_wildcard_same_name: false,
            lost_affinity: false,
            affinity_prov: Unknown,
            collation_prov: NoCollation,
          }),
        )
      } else {
        match out_meta.name {
          Some(n) if !n.is_empty() && n != phys_names[idx] => {
            let q_out = match self.quote_ident(n, out_meta.span) {
              Ok(q) => q
              Err(e) => return Err(e)
            }
            out_items.push(Expr(q_phys, Some(q_out)))
          }
          _ => out_items.push(Expr(q_phys, None))
        }
        out_pos_cols.push(None)
      }
    }
    let outer_sel : SqlSelect = {
      distinct_on: [],
      items: out_items,
      from: Some(q_counted),
      joins: [],
      wheres: [q_side + " = 0", q_lrn + cmp_op + q_rcnt],
      group_by: [],
      havings: [],
      qualifies: [],
      order_by: [],
      pagination: NoPagination,
    }
    return Ok(Done(Select(outer_sel), out_pos_cols, false, NoUnmatSString))
  }
  let side_cid = self.alloc_synth_cid()
  let rcnt_cid = self.alloc_synth_cid()
  let lrn_cid = self.alloc_synth_cid()
  let next_src : Map[Int32, SourceColInfo] = Map([])
  for idx in 0..<k {
    next_src.set(out_cids[idx], {
      phys_name: phys_names[idx],
      table_qualifier: q_counted,
      skip_when_wildcard_selected: false,
      owner_tref_id: None,
      lost_affinity: false,
      affinity_prov: Unknown,
      collation_prov: NoCollation,
    })
  }
  next_src.set(side_cid, {
    phys_name: side_phys,
    table_qualifier: q_counted,
    skip_when_wildcard_selected: false,
    owner_tref_id: None,
    lost_affinity: false,
    affinity_prov: KnownNone,
    collation_prov: NoCollation,
  })
  next_src.set(rcnt_cid, {
    phys_name: rcnt_phys,
    table_qualifier: q_counted,
    skip_when_wildcard_selected: false,
    owner_tref_id: None,
    lost_affinity: false,
    affinity_prov: KnownNone,
    collation_prov: NoCollation,
  })
  next_src.set(lrn_cid, {
    phys_name: lrn_phys,
    table_qualifier: q_counted,
    skip_when_wildcard_selected: false,
    owner_tref_id: None,
    lost_affinity: false,
    affinity_prov: KnownNone,
    collation_prov: NoCollation,
  })
  let next_stage = StageState::new_from_cte(
    counted_cte,
    q_counted,
    next_src,
    Map([]),
    Map([]),
    Map([]),
    Map([]),
    Map([]),
    [],
    inlined_setop_trefs=stage.inlined_setop_trefs,
  )
  next_stage.wheres.push({
    kind: Binary(Eq, { kind: ColumnRef(side_cid), span: sspan, }, {
      kind: Literal(Int("0")),
      span: sspan,
    }),
    span: sspan,
  })
  let cmp_binop : @syntax.BinaryOp = match kind {
    Remove => Gt
    Intersect => Lte
    Append => Gt
  }
  next_stage.wheres.push({
    kind: Binary(cmp_binop, { kind: ColumnRef(lrn_cid), span: sspan, }, {
      kind: ColumnRef(rcnt_cid),
      span: sspan,
    }),
    span: sspan,
  })
  Ok(Continue(next_stage))
}

///|
/// Check whether the trailing suffix `transforms[(setop_idx + 1)..=last_idx]` can attach
/// directly to a top-level (or `is_cte` identity) `SqlBody::Compound` without an outer wrapper CTE.
/// Returns `Some((order_items, limit_sql))` when direct emission is valid.
fn Planner::try_fold_compound_suffix(
  self : Planner,
  stage : StageState,
  out_cids : Array[Int32],
  is_open_wildcard : Bool,
  transforms : Array[@rq.Transform],
  setop_idx : Int32,
  last_idx : Int32,
  is_cte : Bool,
  sspan : @syntax.Span,
) -> Result[(Array[SqlOrderItem], SqlPagination)?, SqlError] {
  guard transforms[last_idx] is Select(final_cids) else { return Ok(None) }
  if final_cids != out_cids {
    return Ok(None)
  }
  if setop_idx + 1 == last_idx {
    return Ok(Some(([], NoPagination)))
  }
  // CTE compound bodies cannot carry trailing `ORDER BY` without `LIMIT`, and
  // any trailing `Sort`/`Take` inside a CTE is handled cleanly by wrapping.
  if is_cte {
    return Ok(None)
  }
  let mut active_sorts : Array[@rq.ColumnSort] = []
  let mut active_take : LimitClause? = None
  let mut saw_take = false
  for j in (setop_idx + 1)..<last_idx {
    match transforms[j] {
      Sort(sorts) => {
        if saw_take {
          return Ok(None)
        }
        active_sorts = sorts
      }
      Take(take) => {
        if !take.partition.is_empty() || saw_take {
          return Ok(None)
        }
        let clause = match eval_take_clause(take, self.dialect, sspan) {
          Ok(c) => c
          Err(e) => return Err(e)
        }
        if !take.sort.is_empty() && active_sorts.is_empty() {
          active_sorts = take.sort
        }
        match clause {
          NoOp => ()
          _ => {
            active_take = Some(clause)
            saw_take = true
          }
        }
      }
      _ => return Ok(None)
    }
  }
  // Verify every `ORDER BY` key is directly resolvable as an unambiguous compound output column.
  let order_items : Array[SqlOrderItem] = []
  if !active_sorts.is_empty() {
    if is_open_wildcard {
      let out_wc = out_cids[0]
      for cs in active_sorts {
        match self.query.column_meta(cs.column) {
          Some(meta) =>
            match (meta.origin, meta.name) {
              (SetOp(_, _, _) | TableColumn(_, _, _), Some(cname)) if !cname.is_empty() &&
                self.cid_matches_setop_wildcard(stage, cs.column, out_wc) => {
                let qn = match self.quote_ident(cname, meta.span) {
                  Ok(q) => q
                  Err(e) => return Err(e)
                }
                order_items.push({ sql: qn, direction: cs.direction, })
              }
              _ => return Ok(None)
            }
          None => return Ok(None)
        }
      }
    } else {
      // Closed compound query: map each `out_cid` to its output name and reject duplicate/anonymous sort keys.
      let name_counts : Map[String, Int32] = Map([])
      let cid_to_name : Map[Int32, String] = Map([])
      for cid in out_cids {
        match self.query.column_meta(cid) {
          Some(meta) =>
            match meta.name {
              Some(n) if !n.is_empty() => {
                let key = ascii_to_lower(n)
                let prev = match name_counts.get(key) {
                  Some(v) => v
                  None => 0
                }
                name_counts.set(key, prev + 1)
                cid_to_name.set(cid, n)
              }
              _ => ()
            }
          None => ()
        }
      }
      for cs in active_sorts {
        match cid_to_name.get(cs.column) {
          Some(n) =>
            match name_counts.get(ascii_to_lower(n)) {
              Some(cnt) if cnt == 1 => {
                let qn = match self.quote_ident(n, sspan) {
                  Ok(q) => q
                  Err(e) => return Err(e)
                }
                order_items.push({ sql: qn, direction: cs.direction, })
              }
              _ => return Ok(None)
            }
          None => return Ok(None)
        }
      }
    }
  }
  let pagination : SqlPagination = match active_take {
    Some(clause) => plan_pagination(clause, self.dialect)
    None => NoPagination
  }
  // MSSQL `TOP (N)` binds to the first `SELECT` arm of a compound `UNION ALL`, and
  // unsorted `OFFSET ... FETCH` needs a synthetic `ORDER BY (SELECT NULL)` which SQL Server
  // rejects on compound set queries (Error 104); wrap in a CTE in both cases.
  if pagination is Top(_) ||
    (
      self.dialect == Mssql &&
      pagination is OffsetFetch(_, _, _) &&
      order_items.is_empty()
    ) {
    return Ok(None)
  }
  Ok(Some((order_items, pagination)))
}

///|
/// Plan a compound set operation (`Append` on Generic/SQLite; `Remove`/`Intersect` on Generic).
fn Planner::apply_compound_setop(
  self : Planner,
  stage : StageState,
  kind : @rq.SetOpKind,
  bottom_tref : @rq.TableRef,
  bottom_decl : @rq.TableDecl,
  out_cids : Array[Int32],
  left_cids : Array[Int32],
  right_cids : Array[Int32],
  is_open_wildcard : Bool,
  transforms : Array[@rq.Transform],
  setop_idx : Int32,
  last_idx : Int32,
  is_cte : Bool,
  sspan : @syntax.Span,
) -> Result[SetOpOutcome, SqlError] {
  let sql_op : SqlSetOp = match kind {
    Append => UnionAll
    Remove => ExceptAll
    Intersect => IntersectAll
  }
  let folded = match
    self.try_fold_compound_suffix(
      stage, out_cids, is_open_wildcard, transforms, setop_idx, last_idx, is_cte,
      sspan,
    ) {
    Ok(f) => f
    Err(e) => return Err(e)
  }
  let will_wrap_in_cte = folded is None || is_cte
  if self.dialect == Sqlite && is_open_wildcard && will_wrap_in_cte {
    return Err(
      SqlError::new(
        UnsupportedFeature,
        "SQLite cannot wrap an open-wildcard `append` in a CTE without risking compound column affinity coercion",
        sspan,
        hint="close both inputs with an explicit `select { ... }` before adding transforms after `append`",
      ),
    )
  }
  let k = out_cids.length()
  let reserved = self.collect_reserved_internal_names()
  // 1. Split shared windows / shared `SString` computes on closed left branch, then render LEFT branch.
  let stage = if !is_open_wildcard {
    match self.prepare_closed_left_setop_stage(stage, left_cids, sspan) {
      Ok(s) => s
      Err(e) => return Err(e)
    }
  } else {
    stage
  }
  let left_needs_cte = stage.has_take ||
    !stage.distinct_on.is_empty() ||
    !stage.qualifies.is_empty() ||
    (
      !is_open_wildcard &&
      self.stage_needs_global_agg_wrapper(stage, left_cids, sspan)
    )
  let left_provs : Array[(SqliteAffinityProv, SqliteCollationProv, Bool)] = []
  if !is_open_wildcard {
    for idx in 0..<k {
      left_provs.push(self.stage_col_provenance(stage, left_cids[idx], sspan))
    }
  }
  let mut left_unmat_ss : UnmatSStringKind = NoUnmatSString
  let left_sel_raw : SqlSelect = if left_needs_cte {
    let (l_cte_sel, l_pcols, _) = match
      self.render_stage_select(
        stage,
        left_cids,
        stage.has_take,
        true,
        false,
        !is_open_wildcard,
        None,
        sspan,
      ) {
      Ok(t) => t
      Err(e) => return Err(e)
    }
    let l_cte_name = match self.alloc_cte_name(sspan) {
      Ok(n) => n
      Err(e) => return Err(e)
    }
    let q_l_cte = match self.quote_ident(l_cte_name, sspan) {
      Ok(q) => q
      Err(e) => return Err(e)
    }
    let l_mat = self.cte_needs_sqlite_materialized(stage, left_cids, sspan)
    match self.push_cte(l_cte_name, Select(l_cte_sel), l_mat, sspan) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
    left_unmat_ss = classify_stage_cte_unmat_sstring(
      stage, left_cids, l_mat, sspan,
    )
    let items : Array[SqlSelectItem] = []
    if is_open_wildcard {
      items.push(Wildcard)
    } else {
      for idx in 0..<k {
        match l_pcols[idx] {
          Some(pcol) => {
            let q_p = match self.quote_ident(pcol.phys_name, sspan) {
              Ok(q) => q
              Err(e) => return Err(e)
            }
            items.push(Expr(q_p, None))
          }
          None =>
            return Err(
              SqlError::new(
                InvalidIr,
                "missing physical CTE column name for left set-op column \{idx}",
                sspan,
              ),
            )
        }
      }
    }
    {
      distinct_on: [],
      items,
      from: Some(q_l_cte),
      joins: [],
      wheres: [],
      group_by: [],
      havings: [],
      qualifies: [],
      order_by: [],
      pagination: NoPagination,
    }
  } else {
    let (sel, _, _) = match
      self.render_stage_select(
        stage,
        left_cids,
        false,
        false,
        false,
        false,
        None,
        sspan,
      ) {
      Ok(t) => t
      Err(e) => return Err(e)
    }
    left_unmat_ss = classify_stage_cte_unmat_sstring(
      stage, left_cids, false, sspan,
    )
    sel
  }
  // 2. Render RIGHT branch (keeping zero-CTE direct `SELECT` for `ExternRef` and simple anonymous `Pipeline`s;
  //    caching named `let`s and isolating `LIMIT`/`ORDER BY`/nested compounds/`Literal`/`SString` in CTEs).
  let mut right_unmat_ss : UnmatSStringKind = NoUnmatSString
  let right_provs : Array[(SqliteAffinityProv, SqliteCollationProv, Bool)] = []
  let right_sel_raw : SqlSelect = match bottom_decl.relation.kind {
    ExternRef(parts) => {
      let q_path = match
        self.quote_table_path(parts, bottom_decl.relation.span) {
        Ok(q) => q
        Err(e) => return Err(e)
      }
      if is_open_wildcard {
        {
          distinct_on: [],
          items: [Wildcard],
          from: Some(q_path),
          joins: [],
          wheres: [],
          group_by: [],
          havings: [],
          qualifies: [],
          order_by: [],
          pagination: NoPagination,
        }
      } else {
        for rel_col in bottom_decl.relation.columns {
          match rel_col {
            Single(Some(cname)) if !cname.is_empty() => ()
            _ =>
              return Err(
                SqlError::new(
                  InvalidIr,
                  "closed external table column must have a non-empty name",
                  bottom_decl.relation.span,
                ),
              )
          }
        }
        let path_key = extern_table_path_key(parts)
        let cid_to_col : Map[Int32, String] = Map([])
        for pair in bottom_tref.columns {
          match pair {
            (Single(Some(cname)), cid) if !cname.is_empty() =>
              cid_to_col.set(cid, cname)
            _ => ()
          }
        }
        let r_items : Array[SqlSelectItem] = []
        for idx in 0..<k {
          let rcid = right_cids[idx]
          let cname = match cid_to_col.get(rcid) {
            Some(c) => c
            None =>
              return Err(
                SqlError::new(
                  InvalidIr,
                  "closed right-hand external table column cid \{rcid} is missing a column name",
                  sspan,
                ),
              )
          }
          let q_col = match self.quote_ident(cname, bottom_decl.relation.span) {
            Ok(q) => q
            Err(e) => return Err(e)
          }
          r_items.push(Expr(q_col, None))
          right_provs.push(
            (ExternCol(path_key, ascii_to_lower(cname)), HasCollation, false),
          )
        }
        {
          distinct_on: [],
          items: r_items,
          from: Some(q_path),
          joins: [],
          wheres: [],
          group_by: [],
          havings: [],
          qualifies: [],
          order_by: [],
          pagination: NoPagination,
        }
      }
    }
    Pipeline(inner_trs) if bottom_decl.name is None &&
      (
        is_open_wildcard ||
        right_cids_match_tref_identity(bottom_tref, right_cids)
      ) => {
      if self.active_table_decls.contains(bottom_decl.id) {
        return Err(
          SqlError::new(
            InvalidIr,
            "cyclic table declaration dependency detected for table id \{bottom_decl.id}",
            sspan,
          ),
        )
      }
      self.active_table_decls.push(bottom_decl.id)
      let plan_res = self.plan_pipeline(
        inner_trs,
        bottom_decl.relation.span,
        true,
        false,
      )
      let _ = self.active_table_decls.pop()
      let (r_body, r_pcols, r_needs_mat, r_unmat_ss, r_wc_has_extra) = match
        plan_res {
        Ok(q) => q
        Err(e) => return Err(e)
      }
      if is_open_wildcard && r_wc_has_extra {
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "open-wildcard `\{kind.as_str()}` cannot combine a branch whose CTE projects extra hidden columns alongside `*`",
            sspan,
            hint="close both inputs with an explicit `select { ... }`",
          ),
        )
      }
      if !is_open_wildcard {
        if r_pcols.length() < k {
          return Err(
            SqlError::new(
              InvalidIr,
              "right-hand set-op pipeline returned \{r_pcols.length()} column(s), expected \{k}",
              sspan,
            ),
          )
        }
        for idx in 0..<k {
          match r_pcols[idx] {
            Some(pcol) =>
              right_provs.push(
                (pcol.affinity_prov, pcol.collation_prov, pcol.lost_affinity),
              )
            None => right_provs.push((Unknown, NoCollation, false))
          }
        }
      }
      match r_body {
        Select(rsel) if rsel.pagination is NoPagination &&
          rsel.order_by.is_empty() &&
          rsel.distinct_on.is_empty() &&
          rsel.qualifies.is_empty() &&
          !r_needs_mat => {
          right_unmat_ss = r_unmat_ss
          rsel
        }
        _ => {
          let r_cte_name = match self.alloc_cte_name(sspan) {
            Ok(n) => n
            Err(e) => return Err(e)
          }
          let q_r_cte = match self.quote_ident(r_cte_name, sspan) {
            Ok(q) => q
            Err(e) => return Err(e)
          }
          match self.push_cte(r_cte_name, r_body, r_needs_mat, sspan) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
          right_unmat_ss = if r_needs_mat { NoUnmatSString } else { r_unmat_ss }
          let items : Array[SqlSelectItem] = []
          if is_open_wildcard {
            items.push(Wildcard)
          } else {
            for idx in 0..<k {
              match r_pcols[idx] {
                Some(pcol) => {
                  let q_p = match self.quote_ident(pcol.phys_name, sspan) {
                    Ok(q) => q
                    Err(e) => return Err(e)
                  }
                  items.push(Expr(q_p, None))
                }
                None =>
                  return Err(
                    SqlError::new(
                      InvalidIr,
                      "missing physical CTE column name for right set-op column \{idx}",
                      sspan,
                    ),
                  )
              }
            }
          }
          {
            distinct_on: [],
            items,
            from: Some(q_r_cte),
            joins: [],
            wheres: [],
            group_by: [],
            havings: [],
            qualifies: [],
            order_by: [],
            pagination: NoPagination,
          }
        }
      }
    }
    _ => {
      let mat_r = match self.materialize_table_decl(bottom_decl, false, sspan) {
        Ok(m) => m
        Err(e) => return Err(e)
      }
      if is_open_wildcard && mat_r.wildcard_has_extra_cols {
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "open-wildcard `\{kind.as_str()}` cannot combine a branch whose CTE projects extra hidden columns alongside `*`",
            sspan,
            hint="close both inputs with an explicit `select { ... }`",
          ),
        )
      }
      right_unmat_ss = mat_r.unmat_sstring
      let q_r_cte = match self.quote_ident(mat_r.cte_name, sspan) {
        Ok(q) => q
        Err(e) => return Err(e)
      }
      let items : Array[SqlSelectItem] = []
      if is_open_wildcard {
        items.push(Wildcard)
      } else {
        let r_pcols = match
          map_closed_right_cids_to_pos_cols(
            bottom_tref, mat_r, right_cids, sspan,
          ) {
          Ok(cols) => cols
          Err(e) => return Err(e)
        }
        for idx in 0..<k {
          right_provs.push(
            (
              r_pcols[idx].affinity_prov,
              r_pcols[idx].collation_prov,
              r_pcols[idx].lost_affinity,
            ),
          )
          let q_p = match self.quote_ident(r_pcols[idx].phys_name, sspan) {
            Ok(q) => q
            Err(e) => return Err(e)
          }
          items.push(Expr(q_p, None))
        }
      }
      {
        distinct_on: [],
        items,
        from: Some(q_r_cte),
        joins: [],
        wheres: [],
        group_by: [],
        havings: [],
        qualifies: [],
        order_by: [],
        pagination: NoPagination,
      }
    }
  }
  // 3. Align output column names on LEFT arm (and apply SQLite per-column affinity guard when wrapping in a CTE).
  let final_left_items : Array[SqlSelectItem] = []
  let final_right_items : Array[SqlSelectItem] = []
  let out_pos_cols : Array[CtePosCol?] = []
  let used_cte_names : Map[String, Bool] = Map([])
  if is_open_wildcard {
    for it in left_sel_raw.items {
      final_left_items.push(it)
    }
    for it in right_sel_raw.items {
      final_right_items.push(it)
    }
    out_pos_cols.push(None)
  } else {
    if left_sel_raw.items.length() != k ||
      right_sel_raw.items.length() != k ||
      left_provs.length() != k ||
      right_provs.length() != k {
      return Err(
        SqlError::new(
          InvalidIr,
          "set-op branch projection length mismatch (expected \{k} columns)",
          sspan,
        ),
      )
    }
    for idx in 0..<k {
      let out_meta = match self.require_column_meta(out_cids[idx], sspan) {
        Ok(m) => m
        Err(e) => return Err(e)
      }
      let (l_aff, l_coll, l_lost) = left_provs[idx]
      let (r_aff, _, r_lost) = right_provs[idx]
      let need_sqlite_plus = self.dialect == Sqlite &&
        will_wrap_in_cte &&
        (l_lost || r_lost || !sqlite_affinities_provably_same(l_aff, r_aff))
      let out_aff : SqliteAffinityProv = if need_sqlite_plus {
        Unknown
      } else if sqlite_affinities_provably_same(l_aff, r_aff) {
        l_aff
      } else {
        Unknown
      }
      let out_lost = l_lost || r_lost || need_sqlite_plus
      if will_wrap_in_cte {
        let phys_name = match out_meta.name {
          Some(n) if !n.is_empty() &&
            !used_cte_names.contains(ascii_to_lower(n)) => {
            used_cte_names.set(ascii_to_lower(n), true)
            n
          }
          _ => self.alloc_internal_col_name(used_cte_names, reserved)
        }
        let q_phys = match self.quote_ident(phys_name, out_meta.span) {
          Ok(q) => q
          Err(e) => return Err(e)
        }
        let l_item = if need_sqlite_plus {
          wrap_select_item_unary_plus(left_sel_raw.items[idx], Some(q_phys))
        } else {
          match left_sel_raw.items[idx] {
            Expr(expr_sql, _) =>
              if expr_sql == q_phys {
                Expr(expr_sql, None)
              } else {
                Expr(expr_sql, Some(q_phys))
              }
            other => other
          }
        }
        let r_item = if need_sqlite_plus {
          wrap_select_item_unary_plus(right_sel_raw.items[idx], None)
        } else {
          right_sel_raw.items[idx]
        }
        final_left_items.push(l_item)
        final_right_items.push(r_item)
        out_pos_cols.push(
          Some({
            phys_name,
            projected_with_wildcard_same_name: false,
            lost_affinity: out_lost,
            affinity_prov: out_aff,
            collation_prov: l_coll,
          }),
        )
      } else {
        // Direct top-level compound output: align left arm alias with `out_meta.name`
        // (e.g. left `id + 1`, right `v = id + 2` -> `id + 1 AS v`, or hand-crafted RQ rename).
        let l_item = match (left_sel_raw.items[idx], out_meta.name) {
          (Expr(expr_sql, _), Some(n)) if !n.is_empty() => {
            let q_n = match self.quote_ident(n, out_meta.span) {
              Ok(q) => q
              Err(e) => return Err(e)
            }
            if expr_sql == q_n {
              Expr(expr_sql, None)
            } else {
              Expr(expr_sql, Some(q_n))
            }
          }
          (item, _) => item
        }
        final_left_items.push(l_item)
        final_right_items.push(right_sel_raw.items[idx])
        out_pos_cols.push(None)
      }
    }
  }
  let left_sel : SqlSelect = { ..left_sel_raw, items: final_left_items, }
  let right_sel : SqlSelect = { ..right_sel_raw, items: final_right_items, }
  let compound_unmat_ss = merge_unmat_sstring(left_unmat_ss, right_unmat_ss)
  match folded {
    Some((order_items, pagination)) => {
      let done_mat = is_cte &&
        self.dialect == Sqlite &&
        compound_unmat_ss != NoUnmatSString
      return Ok(
        Done(
          Compound(left_sel, [(sql_op, right_sel)], order_items, pagination),
          out_pos_cols,
          done_mat,
          if done_mat {
            NoUnmatSString
          } else {
            compound_unmat_ss
          },
        ),
      )
    }
    None => ()
  }
  // 4. Materialize compound result into a CTE and open a fresh `StageState` for downstream transforms.
  let cte_name = match self.alloc_cte_name(sspan) {
    Ok(n) => n
    Err(e) => return Err(e)
  }
  let q_cte = match self.quote_ident(cte_name, sspan) {
    Ok(q) => q
    Err(e) => return Err(e)
  }
  let compound_mat = self.dialect == Sqlite &&
    compound_unmat_ss != NoUnmatSString
  match
    self.push_cte(
      cte_name,
      Compound(left_sel, [(sql_op, right_sel)], [], NoPagination),
      compound_mat,
      sspan,
    ) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let next_unmat_ss : UnmatSStringKind = if compound_mat {
    NoUnmatSString
  } else {
    compound_unmat_ss
  }
  if is_open_wildcard {
    let out_wc = out_cids[0]
    let synth_tid = self.alloc_synth_tref_id()
    let next_active_tref_quals : Map[Int32, String] = Map([])
    next_active_tref_quals.set(synth_tid, q_cte)
    let next_wcs : Map[Int32, Int32] = Map([])
    next_wcs.set(out_wc, synth_tid)
    let next_setop_wcs : Map[Int32, Int32] = Map([])
    next_setop_wcs.set(out_wc, synth_tid)
    let next_inlined_map : Map[Int32, Int32] = Map([])
    for k_id, v_id in stage.inlined_tref_map {
      next_inlined_map.set(k_id, v_id)
    }
    match stage.inlined_setop_trefs.get(out_wc) {
      Some(outer_tids) =>
        for otid in outer_tids {
          next_inlined_map.set(otid, synth_tid)
        }
      None => ()
    }
    return Ok(
      Continue(
        StageState::new_from_cte(
          cte_name,
          q_cte,
          Map([]),
          next_active_tref_quals,
          next_inlined_map,
          stage.inlined_remapped_cids,
          next_wcs,
          Map([]),
          [],
          setop_wc_owners=next_setop_wcs,
          inlined_setop_trefs=stage.inlined_setop_trefs,
          unmat_sstring_source=next_unmat_ss,
        ),
      ),
    )
  }
  let next_src : Map[Int32, SourceColInfo] = Map([])
  for idx in 0..<k {
    match out_pos_cols[idx] {
      Some(pcol) =>
        next_src.set(out_cids[idx], {
          phys_name: pcol.phys_name,
          table_qualifier: q_cte,
          skip_when_wildcard_selected: false,
          owner_tref_id: None,
          lost_affinity: pcol.lost_affinity,
          affinity_prov: pcol.affinity_prov,
          collation_prov: pcol.collation_prov,
        })
      None => ()
    }
  }
  Ok(
    Continue(
      StageState::new_from_cte(
        cte_name,
        q_cte,
        next_src,
        Map([]),
        Map([]),
        Map([]),
        Map([]),
        Map([]),
        [],
        inlined_setop_trefs=stage.inlined_setop_trefs,
        unmat_sstring_source=next_unmat_ss,
      ),
    ),
  )
}

///|
/// Pre-materialized right-hand table target for a `Join` inside a recursive `loop` step
/// (emitted before the recursive CTE so topological CTE order and `max_cte_count` stay exact).
priv enum PreMatLoopJoin {
  Extern(Array[String], @syntax.Span)
  Cte(String, MaterializedTable, @rq.TableDecl)
}

///|
/// Check whether `expr` directly or transitively (through `stage.stage_computes`) references
/// any `cid` present in `target_cids` (cycle-safe).
fn expr_uses_any_cid_transitively(
  stage : StageState,
  expr : @rq.Expr,
  target_cids : Map[Int32, Bool],
  visited : Map[Int32, Bool],
) -> Bool {
  if target_cids.is_empty() {
    return false
  }
  let refs : Array[Int32] = []
  let seen : Map[Int32, Bool] = Map([])
  collect_expr_cids(expr, refs, seen)
  for cid in refs {
    if target_cids.contains(cid) {
      return true
    }
    if !visited.contains(cid) {
      match stage.stage_computes.get(cid) {
        Some(comp) => {
          visited.set(cid, true)
          let hit = expr_uses_any_cid_transitively(
            stage,
            comp.expr,
            target_cids,
            visited,
          )
          visited.remove(cid)
          if hit {
            return true
          }
        }
        None => ()
      }
    }
  }
  false
}

///|
/// Validate that `cid` is visible after any intermediate `Select` in a `loop` step.
fn Planner::check_loop_step_cid_visible(
  self : Planner,
  stage : StageState,
  cid : Int32,
  visible_cids : Map[Int32, Bool]?,
  visible_wc_trefs : Map[Int32, Bool]?,
  span : @syntax.Span,
) -> Result[Unit, SqlError] {
  match visible_cids {
    None => Ok(())
    Some(vcids) => {
      if vcids.contains(cid) {
        return Ok(())
      }
      match visible_wc_trefs {
        Some(vwc) =>
          match self.query.column_meta(cid) {
            Some(meta) =>
              match meta.origin {
                TableColumn(_, tid, _) => {
                  let rtid = resolve_inlined_tref_id(
                    tid,
                    stage.inlined_tref_map,
                  )
                  if vwc.contains(rtid) {
                    return Ok(())
                  }
                }
                _ => ()
              }
            None => ()
          }
        None => ()
      }
      Err(
        SqlError::new(
          InvalidIr,
          "column id \{cid} is not in scope after intermediate `Select` in `loop` step",
          span,
        ),
      )
    }
  }
}

///|
/// Validate that every direct `ColumnRef` in `expr` is visible after any intermediate `Select`
/// in a `loop` step.
fn Planner::check_loop_step_expr_visible(
  self : Planner,
  stage : StageState,
  expr : @rq.Expr,
  visible_cids : Map[Int32, Bool]?,
  visible_wc_trefs : Map[Int32, Bool]?,
  span : @syntax.Span,
) -> Result[Unit, SqlError] {
  if visible_cids is None {
    return Ok(())
  }
  let refs : Array[Int32] = []
  let seen : Map[Int32, Bool] = Map([])
  collect_expr_cids(expr, refs, seen)
  for cid in refs {
    match
      self.check_loop_step_cid_visible(
        stage, cid, visible_cids, visible_wc_trefs, span,
      ) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
  }
  Ok(())
}

///|
/// Check whether two `TableRef.columns` arrays are identical element-for-element.
fn tref_columns_equal(
  a : Array[(@rq.RelationColumn, Int32)],
  b : Array[(@rq.RelationColumn, Int32)],
) -> Bool {
  if a.length() != b.length() {
    return false
  }
  for i in 0..<a.length() {
    let (rc1, id1) = a[i]
    let (rc2, id2) = b[i]
    if rc1 != rc2 || id1 != id2 {
      return false
    }
  }
  true
}

///|
/// Plan and materialize a recursive `RelationKind::Loop(initial_tref, self_ref, step)` into
/// a `WITH RECURSIVE` CTE (emitting any required precursor initial CTEs and `step` `Join`
/// helper CTEs strictly before the recursive CTE).
fn Planner::materialize_loop_table_decl(
  self : Planner,
  enclosing_decl_id : Int32?,
  loop_rel_cols : Array[@rq.RelationColumn],
  initial_tref : @rq.TableRef,
  self_ref : @rq.TableRef,
  step : Array[@rq.Transform],
  span : @syntax.Span,
) -> Result[MaterializedTable, SqlError] {
  // 0. Check dialect support for recursive CTEs (`loop`).
  if !dialect_supports_recursive_cte(self.dialect) {
    return Err(
      SqlError::new(
        UnsupportedFeature,
        "recursive `loop` is not supported in `\{self.dialect.as_str()}`",
        span,
        hint="use a dialect with verified recursive CTE support such as `sql.postgres`, `sql.duckdb`, `sql.sqlite`, or `sql.snowflake`",
      ),
    )
  }
  // 1. Fail-fast structural validation of `step`, `self_ref`, and `initial_tref`.
  if step.length() < 2 {
    return Err(
      SqlError::new(
        InvalidIr,
        "`loop` step pipeline must start with `From` and end with `Select`",
        span,
      ),
    )
  }
  guard step[0] is From(step_from_tref) else {
    return Err(
      SqlError::new(
        InvalidIr,
        "`loop` step pipeline must start with `From` referencing the recursive table",
        span,
      ),
    )
  }
  let last_idx = step.length() - 1
  guard step[last_idx] is Select(step_select_cids) else {
    return Err(
      SqlError::new(
        InvalidIr,
        "`loop` step pipeline must end with `Select`",
        span,
      ),
    )
  }
  match enclosing_decl_id {
    Some(tid) =>
      if self_ref.source != tid ||
        step_from_tref.source != tid ||
        step_from_tref.id != self_ref.id ||
        !tref_columns_equal(step_from_tref.columns, self_ref.columns) {
        return Err(
          SqlError::new(
            InvalidIr,
            "`loop` step `From` does not match enclosing recursive `self_ref`",
            span,
          ),
        )
      }
    None =>
      if step_from_tref.id != self_ref.id ||
        step_from_tref.source != self_ref.source ||
        !tref_columns_equal(step_from_tref.columns, self_ref.columns) {
        return Err(
          SqlError::new(
            InvalidIr,
            "`loop` step `From` does not match recursive `self_ref`",
            span,
          ),
        )
      }
  }
  if initial_tref.source == self_ref.source {
    return Err(
      SqlError::new(
        InvalidIr,
        "`loop` initial relation cannot directly reference the recursive table itself",
        span,
      ),
    )
  }
  let initial_decl = match self.require_table_decl(initial_tref.source, span) {
    Ok(d) => d
    Err(e) => return Err(e)
  }
  for pair in initial_tref.columns {
    let (_, cid) = pair
    match self.validate_setop_origin_acyclic(cid, span) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
  }
  for pair in self_ref.columns {
    let (_, cid) = pair
    match self.validate_setop_origin_acyclic(cid, span) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
  }
  for cid in step_select_cids {
    match self.validate_setop_origin_acyclic(cid, span) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
  }
  // 2. Fail-fast transform whitelist check across `step[1..<last_idx]`.
  for i in 1..<last_idx {
    match step[i] {
      From(_) =>
        return Err(
          SqlError::new(
            InvalidIr,
            "`loop` step cannot contain a second `From` transform",
            span,
          ),
        )
      Sort(sorts) =>
        if !sorts.is_empty() {
          return Err(
            SqlError::new(
              UnsupportedFeature,
              "`sort` inside `loop` step is not supported in SQL `WITH RECURSIVE`",
              span,
              hint="apply `sort` after `loop`",
            ),
          )
        }
      Take(_) =>
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "`take` inside `loop` step is not supported in SQL `WITH RECURSIVE`",
            span,
            hint="apply `take` after `loop` or guard recursion with a `filter` condition",
          ),
        )
      Aggregate(_, _) =>
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "`aggregate`/`group` inside `loop` step is not supported in SQL `WITH RECURSIVE`",
            span,
            hint="aggregate after `loop` or in a non-recursive helper relation",
          ),
        )
      SetOp(kind, _, _, sspan) =>
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "set operation `\{kind.as_str()}` inside `loop` step is not supported in SQL `WITH RECURSIVE`",
            sspan,
          ),
        )
      Compute(comp) => {
        if comp.is_aggregation {
          return Err(
            SqlError::new(
              UnsupportedFeature,
              "aggregate expression inside `loop` step is not supported in SQL `WITH RECURSIVE`",
              comp.span,
            ),
          )
        }
        if comp.window is Some(_) {
          return Err(
            SqlError::new(
              UnsupportedFeature,
              "window function inside `loop` step is not supported in SQL `WITH RECURSIVE`",
              comp.span,
            ),
          )
        }
      }
      Join(side, right_tref, _, jspan) => {
        if side == Right || side == Full {
          let side_str = match side {
            Right => "right"
            Full => "full"
            Inner => "inner"
            Left => "left"
          }
          return Err(
            SqlError::new(
              UnsupportedFeature,
              "`\{side_str}` join inside `loop` step is not supported in SQL `WITH RECURSIVE`",
              jspan,
              hint="use `inner` or `left` join so the recursive relation stays on the preserved side",
            ),
          )
        }
        if right_tref.source == self_ref.source {
          return Err(
            SqlError::new(
              UnsupportedFeature,
              "self-join referencing the recursive `loop` relation inside `loop` step is not supported in SQL `WITH RECURSIVE`",
              jspan,
            ),
          )
        }
        match self.require_table_decl(right_tref.source, jspan) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
      }
      Filter(_) | Select(_) => ()
    }
  }
  // 3. Validate open vs closed schema shape strictly from `loop_rel_cols` & `initial_decl.relation.columns`.
  let mut loop_wc : Int32 = 0
  let mut loop_single : Int32 = 0
  for col in loop_rel_cols {
    match col {
      Wildcard => loop_wc += 1
      Single(_) => loop_single += 1
    }
  }
  let mut init_wc : Int32 = 0
  let mut init_single : Int32 = 0
  for col in initial_decl.relation.columns {
    match col {
      Wildcard => init_wc += 1
      Single(_) => init_single += 1
    }
  }
  if loop_rel_cols.is_empty() || initial_decl.relation.columns.is_empty() {
    return Err(
      SqlError::new(
        InvalidIr,
        "`loop` relation must have at least one column",
        span,
      ),
    )
  }
  let is_closed = loop_wc == 0 &&
    loop_single >= 1 &&
    init_wc == 0 &&
    init_single == loop_single
  let is_open = loop_wc == 1 &&
    loop_single == 0 &&
    init_wc == 1 &&
    init_single == 0
  if !is_closed && !is_open {
    return Err(
      SqlError::new(
        UnsupportedFeature,
        "recursive `loop` requires either closed schemas (`select { ... }`) with matching column counts or a plain single-table wildcard (`*`) without extra derived columns",
        span,
        hint="close the schema before and inside `loop` with an explicit `select { ... }`",
      ),
    )
  }
  if is_open && requires_recursive_column_list(self.dialect) {
    return Err(
      SqlError::new(
        UnsupportedFeature,
        "open-wildcard recursive `loop` is not supported in `\{self.dialect.as_str()}` because it requires an explicit recursive CTE column list",
        span,
        hint="close the schema before and inside `loop` with an explicit `select { ... }`",
      ),
    )
  }
  let k = loop_single
  if is_closed {
    if self_ref.columns.length() != k ||
      initial_tref.columns.length() < k ||
      step_select_cids.length() != k {
      return Err(
        SqlError::new(
          InvalidIr,
          "closed `loop` column counts do not match (`initial`, `self_ref`, and `step` must all have \{k} column(s))",
          span,
        ),
      )
    }
    for idx in 0..<k {
      match (self_ref.columns[idx].0, initial_tref.columns[idx].0) {
        (Single(_), Single(_)) => ()
        _ =>
          return Err(
            SqlError::new(
              InvalidIr,
              "closed `loop` cannot contain wildcard column at position \{idx}",
              span,
            ),
          )
      }
      if self.is_wildcard_cid(step_select_cids[idx]) {
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "closed `loop` step cannot project a wildcard column",
            span,
            hint="close the `loop` step with an explicit `select { ... }`",
          ),
        )
      }
    }
  } else {
    if self_ref.columns.is_empty() || initial_tref.columns.is_empty() {
      return Err(
        SqlError::new(
          InvalidIr,
          "open-wildcard `loop` requires wildcard columns on `initial` and `self_ref`",
          span,
        ),
      )
    }
    guard initial_tref.columns[0].0 is Wildcard else {
      return Err(
        SqlError::new(
          InvalidIr,
          "open-wildcard `loop` initial `TableRef` must begin with `Wildcard`",
          span,
        ),
      )
    }
    guard self_ref.columns[0] is (Wildcard, self_wc_cid) else {
      return Err(
        SqlError::new(
          InvalidIr,
          "open-wildcard `loop` `self_ref` must begin with `Wildcard`",
          span,
        ),
      )
    }
    for idx in 1..<self_ref.columns.length() {
      match self_ref.columns[idx].0 {
        Single(Some(cname)) if !cname.is_empty() => ()
        _ =>
          return Err(
            SqlError::new(
              InvalidIr,
              "open-wildcard `loop` `self_ref` materialized column at index \{idx} must have a non-empty name",
              span,
            ),
          )
      }
    }
    if step_select_cids.length() != 1 || step_select_cids[0] != self_wc_cid {
      return Err(
        SqlError::new(
          UnsupportedFeature,
          "open-wildcard `loop` step cannot add, drop, or replace columns without an explicit `select { ... }`",
          span,
          hint="close the schema before and inside `loop` with an explicit `select { ... }`",
        ),
      )
    }
  }
  // 4. Plan / materialize the base (`initial`) arm, emitting any needed precursor CTE(s) first.
  let (base_select_raw, base_pos_cols, base_unmat_ss) = match
    self.plan_loop_base(initial_decl, is_open, k, span) {
    Ok(t) => t
    Err(e) => return Err(e)
  }
  // 5. Pre-materialize every `Join` right-hand table inside `step` (strictly BEFORE `rec_cte`).
  let pre_mat_joins : Map[Int32, PreMatLoopJoin] = Map([])
  for i in 1..<last_idx {
    match step[i] {
      Join(_, right_tref, _, jspan) => {
        let right_decl = match
          self.require_table_decl(right_tref.source, jspan) {
          Ok(d) => d
          Err(e) => return Err(e)
        }
        match right_decl.relation.kind {
          ExternRef(parts) =>
            pre_mat_joins.set(i, Extern(parts, right_decl.relation.span))
          Literal(_, _) | SString(_) | Pipeline(_) | Loop(_, _, _) => {
            if right_decl.relation.kind is Loop(_, _, _) {
              for pair in right_tref.columns {
                let (_, cid) = pair
                match self.validate_setop_origin_acyclic(cid, jspan) {
                  Ok(_) => ()
                  Err(e) => return Err(e)
                }
              }
            }
            if self.table_decl_has_trailing_untaken_sort(right_decl) {
              return Err(
                SqlError::new(
                  UnsupportedFeature,
                  "right-hand table of `join` inside `loop` has an unconsumed trailing `sort` without `take`",
                  jspan,
                  hint="pair `sort` with `take` inside the joined table or apply `sort` after `loop`",
                ),
              )
            }
            let right_has_wc_and_singles = table_decl_has_wildcard_and_singles(
              right_decl,
            )
            if right_has_wc_and_singles &&
              self.table_decl_has_window(right_decl) {
              return Err(
                SqlError::new(
                  UnsupportedFeature,
                  "right-hand table of `join` inside `loop` exposes wildcard plus window columns on an unknown-schema table",
                  jspan,
                  hint="close the joined table with an explicit `select { ... }`",
                ),
              )
            }
            // `step` never selects a joined right-hand table's `*`, so force-alias extra singles
            // whenever the right-hand table mixes wildcard and derived columns (preventing shadowing).
            let mat = match
              self.materialize_table_decl(
                right_decl, right_has_wc_and_singles, jspan,
              ) {
              Ok(m) => m
              Err(e) => return Err(e)
            }
            let mut join_cte_name = mat.cte_name
            if self.dialect == Sqlite && mat.unmat_sstring != NoUnmatSString {
              // Pin branch-local `AS MATERIALIZED` barrier before `rec_cte` so volatile
              // UDFs or coroutines in the joined helper execute once across all iterations.
              let q_orig = match self.quote_ident(mat.cte_name, jspan) {
                Ok(q) => q
                Err(e) => return Err(e)
              }
              let r_mat_cte = match self.alloc_cte_name(jspan) {
                Ok(n) => n
                Err(e) => return Err(e)
              }
              match
                self.push_cte(
                  r_mat_cte,
                  Select({
                    distinct_on: [],
                    items: [Wildcard],
                    from: Some(q_orig),
                    joins: [],
                    wheres: [],
                    group_by: [],
                    havings: [],
                    qualifies: [],
                    order_by: [],
                    pagination: NoPagination,
                  }),
                  true,
                  jspan,
                ) {
                Ok(_) => ()
                Err(e) => return Err(e)
              }
              join_cte_name = r_mat_cte
            }
            pre_mat_joins.set(i, Cte(join_cte_name, mat, right_decl))
          }
        }
      }
      _ => ()
    }
  }
  // 6. Allocate the recursive CTE name (enforcing exact `max_cte_count` now that all precursor
  //    and helper CTEs have been pushed) and plan the single-layer recursive `step` arm.
  let rec_cte_name = match self.alloc_cte_name(span) {
    Ok(n) => n
    Err(e) => return Err(e)
  }
  let q_rec_cte = match self.quote_ident(rec_cte_name, span) {
    Ok(q) => q
    Err(e) => return Err(e)
  }
  let (base_select_final, step_select_final, out_pos_cols, step_has_unmat_ss) = match
    self.plan_loop_step(
      rec_cte_name, q_rec_cte, self_ref, step, step_select_cids, base_select_raw,
      base_pos_cols, pre_mat_joins, is_open, k, span,
    ) {
    Ok(q) => q
    Err(e) => return Err(e)
  }
  self.has_recursive_cte = true
  let rec_col_aliases : Array[String]? = if !is_open &&
    recommends_recursive_column_list(self.dialect) {
    let cols : Array[String] = []
    for idx in 0..<out_pos_cols.length() {
      match out_pos_cols[idx] {
        Some(pcol) =>
          match self.quote_ident(pcol.phys_name, span) {
            Ok(q) => cols.push(q)
            Err(e) => return Err(e)
          }
        None =>
          return Err(
            SqlError::new(
              InvalidIr,
              "missing physical column name for recursive CTE column \{idx}",
              span,
            ),
          )
      }
    }
    Some(cols)
  } else {
    None
  }
  match
    self.push_cte(
      rec_cte_name,
      Compound(
        base_select_final,
        [(UnionAll, step_select_final)],
        [],
        NoPagination,
      ),
      false,
      span,
      column_aliases=rec_col_aliases,
    ) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  // SQLite executes a recursive CTE as a coroutine: single scans never flatten/duplicate
  // volatile expressions, while outer `JOIN`s / set-ops restart it per outer row unless
  // pinned branch-locally with `AS MATERIALIZED` (`CoroutineUnmatSString`).
  let rec_unmat_ss : UnmatSStringKind = if base_unmat_ss != NoUnmatSString ||
    step_has_unmat_ss {
    CoroutineUnmatSString
  } else {
    NoUnmatSString
  }
  Ok({
    cte_name: rec_cte_name,
    pos_cols: out_pos_cols,
    unmat_sstring: rec_unmat_ss,
    wildcard_has_extra_cols: false,
  })
}

///|
/// Plan the base (`initial`) arm of a recursive `loop` CTE, inlining 1-row `Literal`,
/// `ExternRef`, and simple anonymous `Pipeline` bases directly, or emitting cached precursor
/// CTE(s) for named `let`s, multi-row `Literal`, `SString`, chained `Loop`, or pipelines
/// requiring `LIMIT`/`ORDER BY`/`Compound`/`AS MATERIALIZED` isolation.
/// Because PRQL `loop` clears sort order (consistent with `append`'s left input), base
/// pipelines pass `allow_drop_trailing_sort=true` so `sort | take N | derive/select | loop`
/// and `sort | window | loop` (including reused named `let`s via `materialized_drop_sort`)
/// materialize cleanly without losing cache sharing.
fn Planner::plan_loop_base(
  self : Planner,
  initial_decl : @rq.TableDecl,
  is_open : Bool,
  k : Int32,
  span : @syntax.Span,
) -> Result[(SqlSelect, Array[CtePosCol?], UnmatSStringKind), SqlError] {
  match initial_decl.relation.kind {
    ExternRef(parts) => {
      let q_path = match
        self.quote_table_path(parts, initial_decl.relation.span) {
        Ok(q) => q
        Err(e) => return Err(e)
      }
      let path_key = extern_table_path_key(parts)
      if is_open {
        return Ok(
          (
            {
              distinct_on: [],
              items: [Wildcard],
              from: Some(q_path),
              joins: [],
              wheres: [],
              group_by: [],
              havings: [],
              qualifies: [],
              order_by: [],
              pagination: NoPagination,
            },
            [None],
            NoUnmatSString,
          ),
        )
      }
      let reserved = self.collect_reserved_internal_names()
      let used_names : Map[String, Bool] = Map([])
      let items : Array[SqlSelectItem] = []
      let pos_cols : Array[CtePosCol?] = []
      for idx in 0..<k {
        match initial_decl.relation.columns[idx] {
          Single(Some(cname)) if !cname.is_empty() => {
            let q_src = match
              self.quote_ident(cname, initial_decl.relation.span) {
              Ok(q) => q
              Err(e) => return Err(e)
            }
            let phys_name = if !used_names.contains(ascii_to_lower(cname)) {
              used_names.set(ascii_to_lower(cname), true)
              cname
            } else {
              self.alloc_internal_col_name(used_names, reserved)
            }
            let q_out = match
              self.quote_ident(phys_name, initial_decl.relation.span) {
              Ok(q) => q
              Err(e) => return Err(e)
            }
            if phys_name == cname {
              items.push(Expr(q_src, None))
            } else {
              items.push(Expr(q_src, Some(q_out)))
            }
            pos_cols.push(
              Some({
                phys_name,
                projected_with_wildcard_same_name: false,
                lost_affinity: false,
                affinity_prov: ExternCol(path_key, ascii_to_lower(cname)),
                collation_prov: HasCollation,
              }),
            )
          }
          _ =>
            return Err(
              SqlError::new(
                InvalidIr,
                "closed external `loop` base column must have a non-empty name",
                initial_decl.relation.span,
              ),
            )
        }
      }
      Ok(
        (
          {
            distinct_on: [],
            items,
            from: Some(q_path),
            joins: [],
            wheres: [],
            group_by: [],
            havings: [],
            qualifies: [],
            order_by: [],
            pagination: NoPagination,
          },
          pos_cols,
          NoUnmatSString,
        ),
      )
    }
    Literal(col_names, rows) if !is_open && rows.length() == 1 => {
      if col_names.length() != k || rows[0].length() != k {
        return Err(
          SqlError::new(
            InvalidIr,
            "inline literal `loop` base row/column count does not match expected \{k} column(s)",
            initial_decl.relation.span,
          ),
        )
      }
      let reserved = self.collect_reserved_internal_names()
      let used_names : Map[String, Bool] = Map([])
      let empty_ctx : ExprRenderCtx = {
        query: self.query,
        dialect: self.dialect,
        policy: self.policy,
        bindings: Map([]),
        qualify_source_cols: false,
        allow_aggregates: false,
        allow_windows: false,
        order_by_aliases: None,
        order_by_has_wildcard: false,
        expanding_cids: [],
        known_float_cids: self.known_float_cids,
        sstring_source_cids: self.sstring_source_cids,
        non_numeric_cids: self.non_numeric_cids,
        case_depth: 0,
        context: Scalar,
        validate_only: false,
        budget: self.budget,
      }
      let items : Array[SqlSelectItem] = []
      let pos_cols : Array[CtePosCol?] = []
      let mut any_sstring = false
      for idx in 0..<k {
        let cname = col_names[idx]
        let phys_name = if !cname.is_empty() &&
          !used_names.contains(ascii_to_lower(cname)) {
          used_names.set(ascii_to_lower(cname), true)
          cname
        } else {
          self.alloc_internal_col_name(used_names, reserved)
        }
        let q_out = match
          self.quote_ident(phys_name, initial_decl.relation.span) {
          Ok(q) => q
          Err(e) => return Err(e)
        }
        let rendered = match render_expr(rows[0][idx], empty_ctx) {
          Ok(r) => r
          Err(e) => return Err(e)
        }
        items.push(Expr(rendered.sql, Some(q_out)))
        let (aff, coll, col_has_ss, _) = literal_col_info(rows, idx)
        if col_has_ss {
          any_sstring = true
        }
        pos_cols.push(
          Some({
            phys_name,
            projected_with_wildcard_same_name: false,
            lost_affinity: false,
            affinity_prov: aff,
            collation_prov: coll,
          }),
        )
      }
      Ok(
        (
          {
            distinct_on: [],
            items,
            from: if self.dialect == Oracle {
              Some("DUAL")
            } else {
              None
            },
            joins: [],
            wheres: [],
            group_by: [],
            havings: [],
            qualifies: [],
            order_by: [],
            pagination: NoPagination,
          },
          pos_cols,
          if any_sstring {
            FlattenableUnmatSString
          } else {
            NoUnmatSString
          },
        ),
      )
    }
    Pipeline(inner_trs) if initial_decl.name is None => {
      if self.active_table_decls.contains(initial_decl.id) {
        return Err(
          SqlError::new(
            InvalidIr,
            "cyclic table declaration dependency detected for table id \{initial_decl.id}",
            span,
          ),
        )
      }
      self.active_table_decls.push(initial_decl.id)
      let plan_res = self.plan_pipeline(
        inner_trs,
        initial_decl.relation.span,
        true,
        false,
        allow_drop_trailing_sort=true,
      )
      let _ = self.active_table_decls.pop()
      let (b_body, b_pcols, b_needs_mat, b_unmat_ss, b_wc_has_extra) = match
        plan_res {
        Ok(q) => q
        Err(e) => return Err(e)
      }
      if is_open && b_wc_has_extra {
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "open-wildcard `loop` cannot use an initial branch whose CTE projects extra hidden columns alongside `*`",
            span,
            hint="close the schema with an explicit `select { ... }`",
          ),
        )
      }
      if !is_open {
        if b_pcols.length() != k {
          return Err(
            SqlError::new(
              InvalidIr,
              "`loop` initial pipeline returned \{b_pcols.length()} column(s), expected \{k}",
              span,
            ),
          )
        }
        for idx in 0..<k {
          if b_pcols[idx] is None {
            return Err(
              SqlError::new(
                InvalidIr,
                "missing physical CTE column name for `loop` initial column \{idx}",
                span,
              ),
            )
          }
        }
      }
      match b_body {
        Select(bsel) if bsel.pagination is NoPagination &&
          bsel.order_by.is_empty() &&
          bsel.distinct_on.is_empty() &&
          bsel.qualifies.is_empty() &&
          !b_needs_mat &&
          (if is_open {
            bsel.items.length() == 1
          } else {
            bsel.items.length() == k
          }) => Ok((bsel, if is_open { [None] } else { b_pcols }, b_unmat_ss))
        _ => {
          let init_cte_name = match self.alloc_cte_name(span) {
            Ok(n) => n
            Err(e) => return Err(e)
          }
          let q_init_cte = match self.quote_ident(init_cte_name, span) {
            Ok(q) => q
            Err(e) => return Err(e)
          }
          match self.push_cte(init_cte_name, b_body, b_needs_mat, span) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
          let items : Array[SqlSelectItem] = []
          if is_open {
            items.push(Wildcard)
          } else {
            for idx in 0..<k {
              match b_pcols[idx] {
                Some(pcol) => {
                  let q_p = match self.quote_ident(pcol.phys_name, span) {
                    Ok(q) => q
                    Err(e) => return Err(e)
                  }
                  items.push(Expr(q_p, None))
                }
                None =>
                  return Err(
                    SqlError::new(
                      InvalidIr,
                      "missing physical CTE column name for `loop` initial column \{idx}",
                      span,
                    ),
                  )
              }
            }
          }
          let eff_unmat_ss : UnmatSStringKind = if b_needs_mat {
            NoUnmatSString
          } else {
            b_unmat_ss
          }
          Ok(
            (
              {
                distinct_on: [],
                items,
                from: Some(q_init_cte),
                joins: [],
                wheres: [],
                group_by: [],
                havings: [],
                qualifies: [],
                order_by: [],
                pagination: NoPagination,
              },
              if is_open {
                [None]
              } else {
                b_pcols
              },
              eff_unmat_ss,
            ),
          )
        }
      }
    }
    _ => {
      let mat = match
        self.materialize_table_decl(
          initial_decl,
          false,
          span,
          allow_drop_trailing_sort=true,
        ) {
        Ok(m) => m
        Err(e) => return Err(e)
      }
      if is_open && mat.wildcard_has_extra_cols {
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "open-wildcard `loop` cannot use an initial branch whose CTE projects extra hidden columns alongside `*`",
            span,
            hint="close the schema with an explicit `select { ... }`",
          ),
        )
      }
      let q_init_cte = match self.quote_ident(mat.cte_name, span) {
        Ok(q) => q
        Err(e) => return Err(e)
      }
      let items : Array[SqlSelectItem] = []
      if is_open {
        items.push(Wildcard)
        Ok(
          (
            {
              distinct_on: [],
              items,
              from: Some(q_init_cte),
              joins: [],
              wheres: [],
              group_by: [],
              havings: [],
              qualifies: [],
              order_by: [],
              pagination: NoPagination,
            },
            [None],
            mat.unmat_sstring,
          ),
        )
      } else {
        if mat.pos_cols.length() != k {
          return Err(
            SqlError::new(
              InvalidIr,
              "`loop` initial table returned \{mat.pos_cols.length()} column(s), expected \{k}",
              span,
            ),
          )
        }
        for idx in 0..<k {
          match mat.pos_cols[idx] {
            Some(pcol) => {
              let q_p = match self.quote_ident(pcol.phys_name, span) {
                Ok(q) => q
                Err(e) => return Err(e)
              }
              items.push(Expr(q_p, None))
            }
            None =>
              return Err(
                SqlError::new(
                  InvalidIr,
                  "missing physical CTE column name for `loop` initial column \{idx}",
                  span,
                ),
              )
          }
        }
        Ok(
          (
            {
              distinct_on: [],
              items,
              from: Some(q_init_cte),
              joins: [],
              wheres: [],
              group_by: [],
              havings: [],
              qualifies: [],
              order_by: [],
              pagination: NoPagination,
            },
            mat.pos_cols,
            mat.unmat_sstring,
          ),
        )
      }
    }
  }
}

///|
/// Plan the single-layer recursive `step` arm of a `WITH RECURSIVE` CTE, enforcing:
/// - flat `Compute` inlining (with immediate `validate_only` validation),
/// - `Inner`/`Left` `Join` attachment against pre-materialized helpers,
/// - intermediate `Select` visibility tracking without breaking compute expansion,
/// - `SString` pre-join / multi-ref guards (B5),
/// - SQLite column affinity fixed-point (`+(...)` wrapping on both arms + `step`-internal
///   and downstream `lost_affinity` checks),
/// - `step` unmaterialized `SString` detection including `JOIN ON` predicates (N1).
fn Planner::plan_loop_step(
  self : Planner,
  rec_cte_name : String,
  q_rec_cte : String,
  self_ref : @rq.TableRef,
  step : Array[@rq.Transform],
  step_select_cids : Array[Int32],
  base_select_raw : SqlSelect,
  base_pos_cols : Array[CtePosCol?],
  pre_mat_joins : Map[Int32, PreMatLoopJoin],
  is_open : Bool,
  k : Int32,
  span : @syntax.Span,
) -> Result[(SqlSelect, SqlSelect, Array[CtePosCol?], Bool), SqlError] {
  let source_cols : Map[Int32, SourceColInfo] = Map([])
  let wildcard_cids : Map[Int32, Int32] = Map([])
  let active_tref_quals : Map[Int32, String] = Map([])
  if is_open {
    let (_, self_wc_cid) = self_ref.columns[0]
    wildcard_cids.set(self_wc_cid, self_ref.id)
    active_tref_quals.set(self_ref.id, q_rec_cte)
    for idx in 1..<self_ref.columns.length() {
      match self_ref.columns[idx] {
        (Single(Some(cname)), scid) if !cname.is_empty() =>
          source_cols.set(scid, {
            phys_name: cname,
            table_qualifier: q_rec_cte,
            skip_when_wildcard_selected: false,
            owner_tref_id: Some(self_ref.id),
            lost_affinity: false,
            affinity_prov: Unknown,
            collation_prov: HasCollation,
          })
        _ => ()
      }
    }
  } else {
    for idx in 0..<k {
      let (_, scid) = self_ref.columns[idx]
      match base_pos_cols[idx] {
        Some(pcol) =>
          source_cols.set(scid, {
            phys_name: pcol.phys_name,
            table_qualifier: q_rec_cte,
            skip_when_wildcard_selected: false,
            owner_tref_id: Some(self_ref.id),
            lost_affinity: pcol.lost_affinity,
            affinity_prov: pcol.affinity_prov,
            collation_prov: HasCollation,
          })
        None =>
          return Err(
            SqlError::new(
              InvalidIr,
              "missing physical column name for `loop` base column \{idx}",
              span,
            ),
          )
      }
    }
  }
  // Keep `unmat_sstring_source = NoUnmatSString` so `render_stage_select` never attempts to
  // emit an intermediate `AS MATERIALIZED` barrier referencing the not-yet-defined `rec_cte`.
  let step_stage = StageState::new_from_cte(
    rec_cte_name,
    q_rec_cte,
    source_cols,
    active_tref_quals,
    Map([]),
    Map([]),
    wildcard_cids,
    Map([]),
    [],
    unmat_sstring_source=NoUnmatSString,
  )
  let last_idx = step.length() - 1
  let mut visible_cids : Map[Int32, Bool]? = None
  let mut visible_wc_trefs : Map[Int32, Bool]? = None
  let mut saw_join = false
  let ss_computes_so_far : Map[Int32, Bool] = Map([])
  let pre_join_ss_computes : Map[Int32, Bool] = Map([])
  let join_cond_exprs : Array[@rq.Expr] = []
  let step_compute_order : Array[Int32] = []
  for i in 1..<last_idx {
    match step[i] {
      Compute(comp) => {
        match
          self.check_loop_step_expr_visible(
            step_stage,
            comp.expr,
            visible_cids,
            visible_wc_trefs,
            comp.span,
          ) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
        let comp_cids : Array[Int32] = []
        collect_expr_cids(comp.expr, comp_cids, Map([]))
        let vctx = {
          ..self.build_stage_expr_ctx(
            step_stage,
            comp_cids,
            None,
            false,
            true,
            false,
            false,
          ),
          validate_only: true,
        }
        match render_expr(comp.expr, vctx) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
        step_stage.stage_computes.set(comp.id, comp)
        step_compute_order.push(comp.id)
        match visible_cids {
          Some(vcids) => vcids.set(comp.id, true)
          None => ()
        }
        if expr_contains_sstring(comp.expr, step_stage.stage_computes, [comp.id]) {
          ss_computes_so_far.set(comp.id, true)
        }
      }
      Filter(pred) => {
        match
          self.check_loop_step_expr_visible(
            step_stage,
            pred,
            visible_cids,
            visible_wc_trefs,
            pred.span,
          ) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
        let pred_cids : Array[Int32] = []
        collect_expr_cids(pred, pred_cids, Map([]))
        let vctx = {
          ..self.build_stage_expr_ctx(
            step_stage,
            pred_cids,
            None,
            false,
            true,
            false,
            false,
            context=Predicate,
          ),
          validate_only: true,
        }
        match render_expr(pred, vctx) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
        step_stage.wheres.push(pred)
      }
      Join(side, right_tref, cond, jspan) => {
        saw_join = true
        for p in step_stage.wheres {
          if expr_contains_sstring(p, step_stage.stage_computes, []) {
            return Err(
              SqlError::new(
                UnsupportedFeature,
                "filter containing an s-string before `join` inside `loop` step is not supported in SQL `WITH RECURSIVE`",
                p.span,
                hint="move s-string filters after the join or avoid volatile s-strings before joins in `loop`",
              ),
            )
          }
        }
        for cid, _ in ss_computes_so_far {
          pre_join_ss_computes.set(cid, true)
        }
        let table_sql : String = match pre_mat_joins.get(i) {
          Some(Extern(parts, rspan)) => {
            let q_path = match self.quote_table_path(parts, rspan) {
              Ok(q) => q
              Err(e) => return Err(e)
            }
            let path_key = extern_table_path_key(parts)
            let last_seg = parts[parts.length() - 1]
            let preferred_raw = match right_tref.name {
              Some(n) if !n.is_empty() => n
              _ => last_seg
            }
            let (raw_alias, q_alias) = match
              alloc_stage_alias(
                step_stage.used_stage_aliases,
                preferred_raw,
                self.dialect,
                rspan,
              ) {
              Ok(pair) => pair
              Err(e) => return Err(e)
            }
            let tsql = if parts.length() == 1 && raw_alias == last_seg {
              q_path
            } else {
              format_table_alias(q_path, q_alias, self.dialect)
            }
            step_stage.active_tref_quals.set(right_tref.id, q_alias)
            for pair in right_tref.columns {
              match pair {
                (Wildcard, wc_cid) =>
                  step_stage.wildcard_cids.set(wc_cid, right_tref.id)
                (Single(Some(col_name)), cid) =>
                  step_stage.source_cols.set(cid, {
                    phys_name: col_name,
                    table_qualifier: q_alias,
                    skip_when_wildcard_selected: false,
                    owner_tref_id: Some(right_tref.id),
                    lost_affinity: false,
                    affinity_prov: ExternCol(path_key, ascii_to_lower(col_name)),
                    collation_prov: HasCollation,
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
            tsql
          }
          Some(Cte(join_cte_name, mat, right_decl)) => {
            let q_cte = match self.quote_ident(join_cte_name, jspan) {
              Ok(q) => q
              Err(e) => return Err(e)
            }
            let preferred_raw = match right_tref.name {
              Some(n) if !n.is_empty() => n
              _ => join_cte_name
            }
            let (raw_alias, q_alias) = match
              alloc_stage_alias(
                step_stage.used_stage_aliases,
                preferred_raw,
                self.dialect,
                jspan,
              ) {
              Ok(pair) => pair
              Err(e) => return Err(e)
            }
            let tsql = if raw_alias == join_cte_name {
              q_cte
            } else {
              format_table_alias(q_cte, q_alias, self.dialect)
            }
            let mut has_wildcard = false
            for rel_col in right_decl.relation.columns {
              match rel_col {
                Wildcard => has_wildcard = true
                Single(_) => ()
              }
            }
            if has_wildcard {
              step_stage.active_tref_quals.set(right_tref.id, q_alias)
            }
            let pos_count = mat.pos_cols.length()
            for col_i in 0..<right_tref.columns.length() {
              let (rel_col, cid) = right_tref.columns[col_i]
              if col_i < pos_count {
                match (rel_col, mat.pos_cols[col_i]) {
                  (Wildcard, _) =>
                    step_stage.wildcard_cids.set(cid, right_tref.id)
                  (Single(_), Some(pcol)) =>
                    step_stage.source_cols.set(cid, {
                      phys_name: pcol.phys_name,
                      table_qualifier: q_alias,
                      skip_when_wildcard_selected: pcol.projected_with_wildcard_same_name,
                      owner_tref_id: Some(right_tref.id),
                      lost_affinity: pcol.lost_affinity,
                      affinity_prov: pcol.affinity_prov,
                      collation_prov: pcol.collation_prov,
                    })
                  (Single(Some(cname)), None) =>
                    step_stage.source_cols.set(cid, {
                      phys_name: cname,
                      table_qualifier: q_alias,
                      skip_when_wildcard_selected: false,
                      owner_tref_id: Some(right_tref.id),
                      lost_affinity: false,
                      affinity_prov: Unknown,
                      collation_prov: HasCollation,
                    })
                  (Single(None), None) =>
                    return Err(
                      SqlError::new(
                        InvalidIr,
                        "anonymous joined CTE column at position \{col_i} has no mapped physical column name",
                        jspan,
                      ),
                    )
                }
              } else {
                match rel_col {
                  Wildcard => step_stage.wildcard_cids.set(cid, right_tref.id)
                  Single(Some(cname)) =>
                    step_stage.source_cols.set(cid, {
                      phys_name: cname,
                      table_qualifier: q_alias,
                      skip_when_wildcard_selected: false,
                      owner_tref_id: Some(right_tref.id),
                      lost_affinity: false,
                      affinity_prov: self.decl_wildcard_col_affinity(
                        right_decl, cname,
                      ),
                      collation_prov: HasCollation,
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
            tsql
          }
          None =>
            return Err(
              SqlError::new(
                InvalidIr,
                "internal error: missing pre-materialized join at step index \{i}",
                jspan,
              ),
            )
        }
        match visible_cids {
          Some(vcids) =>
            for pair in right_tref.columns {
              let (rc, rcid) = pair
              vcids.set(rcid, true)
              if rc == Wildcard {
                match visible_wc_trefs {
                  Some(vwc) => vwc.set(right_tref.id, true)
                  None => ()
                }
              }
            }
          None => ()
        }
        match
          self.check_loop_step_expr_visible(
            step_stage, cond, visible_cids, visible_wc_trefs, jspan,
          ) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
        match
          self.check_clickhouse_outer_join_cond(
            step_stage,
            side,
            right_tref.id,
            cond,
          ) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
        let cond_cids : Array[Int32] = []
        collect_expr_cids(cond, cond_cids, Map([]))
        let cond_ctx = self.build_stage_expr_ctx(
          step_stage,
          cond_cids,
          None,
          false,
          true,
          false,
          false,
          context=Predicate,
        )
        let cond_rendered = match render_expr(cond, cond_ctx) {
          Ok(r) => r
          Err(e) => return Err(e)
        }
        step_stage.joins.push({
          side,
          is_cross: false,
          table_sql,
          on_sql: cond_rendered.sql,
        })
        join_cond_exprs.push(cond)
      }
      Select(mid_cids) => {
        let new_vcids : Map[Int32, Bool] = Map([])
        let new_vwc : Map[Int32, Bool] = Map([])
        for cid in mid_cids {
          match
            self.check_loop_step_cid_visible(
              step_stage, cid, visible_cids, visible_wc_trefs, span,
            ) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
          if self.is_wildcard_cid(cid) {
            match self.resolve_wildcard_tref_id(step_stage, cid) {
              Some(tid) => {
                new_vwc.set(tid, true)
                new_vcids.set(cid, true)
              }
              None =>
                return Err(
                  SqlError::new(
                    InvalidIr,
                    "wildcard cid \{cid} is not in scope in intermediate `Select` of `loop` step",
                    span,
                  ),
                )
            }
          } else {
            let in_scope = step_stage.source_cols.contains(cid) ||
              step_stage.stage_computes.contains(cid) ||
              self.lookup_stage_source_col(step_stage, cid) is Some(_)
            if !in_scope {
              return Err(
                SqlError::new(
                  InvalidIr,
                  "column id \{cid} is not in scope in intermediate `Select` of `loop` step",
                  span,
                ),
              )
            }
            new_vcids.set(cid, true)
          }
        }
        visible_cids = Some(new_vcids)
        visible_wc_trefs = Some(new_vwc)
      }
      _ => ()
    }
  }
  for cid in step_select_cids {
    match
      self.check_loop_step_cid_visible(
        step_stage, cid, visible_cids, visible_wc_trefs, span,
      ) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
  }
  // Enforce B5: reject any pre-join `SString` compute referenced across the join boundary,
  // and reject any `SString` compute whose dialect-weighted use count across `Select` +
  // `WHERE` + `JOIN ON` is >= 2.
  if saw_join && !pre_join_ss_computes.is_empty() {
    for cond in join_cond_exprs {
      if expr_uses_any_cid_transitively(
          step_stage,
          cond,
          pre_join_ss_computes,
          Map([]),
        ) {
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "computed column containing an s-string defined before `join` inside `loop` step cannot be referenced in the join condition",
            cond.span,
          ),
        )
      }
    }
    for pred in step_stage.wheres {
      if expr_uses_any_cid_transitively(
          step_stage,
          pred,
          pre_join_ss_computes,
          Map([]),
        ) {
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "computed column containing an s-string defined before `join` inside `loop` step cannot be referenced across the join",
            pred.span,
          ),
        )
      }
    }
    for cid in step_select_cids {
      if expr_uses_any_cid_transitively(
          step_stage,
          { kind: ColumnRef(cid), span, },
          pre_join_ss_computes,
          Map([]),
        ) {
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "computed column containing an s-string defined before `join` inside `loop` step cannot be projected across the join",
            span,
            hint="derive s-string columns after `join` inside `loop`",
          ),
        )
      }
    }
  }
  let compute_uses : Map[Int32, Int32] = Map([])
  for cid in step_select_cids {
    count_stage_compute_uses_inner(
      step_stage,
      self.dialect,
      cid,
      1,
      compute_uses,
      Map([]),
    )
  }
  for pred in step_stage.wheres {
    let ec : Map[Int32, Int32] = Map([])
    count_expr_cid_refs_in_pred(pred, self.dialect, ec)
    for rcid, mult in ec {
      count_stage_compute_uses_inner(
        step_stage,
        self.dialect,
        rcid,
        mult,
        compute_uses,
        Map([]),
      )
    }
  }
  for cond in join_cond_exprs {
    let ec : Map[Int32, Int32] = Map([])
    count_expr_cid_refs_in_pred(cond, self.dialect, ec)
    for rcid, mult in ec {
      count_stage_compute_uses_inner(
        step_stage,
        self.dialect,
        rcid,
        mult,
        compute_uses,
        Map([]),
      )
    }
  }
  for cid, cnt in compute_uses {
    if cnt >= 2 && stage_cid_uses_sstring_compute(step_stage, cid) {
      return Err(
        SqlError::new(
          UnsupportedFeature,
          "computed column containing an s-string cannot be referenced multiple times inside a `loop` step",
          span,
          hint="avoid reusing volatile s-string derived columns multiple times inside `loop`",
        ),
      )
    }
  }
  // SQLite affinity fixed-point over closed `loop` columns + `step`-internal `lost_affinity` checks.
  let need_plus : Array[Bool] = []
  let eff_aff : Array[SqliteAffinityProv] = []
  let eff_lost : Array[Bool] = []
  if !is_open {
    for idx in 0..<k {
      need_plus.push(false)
      match base_pos_cols[idx] {
        Some(pcol) => {
          eff_aff.push(pcol.affinity_prov)
          eff_lost.push(pcol.lost_affinity)
        }
        None => {
          eff_aff.push(Unknown)
          eff_lost.push(false)
        }
      }
    }
    if self.dialect == Sqlite {
      let max_rounds = k + 2
      for _ in 0..<max_rounds {
        for idx in 0..<k {
          let (_, scid) = self_ref.columns[idx]
          match step_stage.source_cols.get(scid) {
            Some(info) =>
              step_stage.source_cols.set(scid, {
                ..info,
                affinity_prov: eff_aff[idx],
                lost_affinity: eff_lost[idx],
              })
            None => ()
          }
        }
        let mut changed = false
        for idx in 0..<k {
          let (s_aff, _, s_lost) = self.stage_col_provenance(
            step_stage,
            step_select_cids[idx],
            span,
          )
          let col_needs_plus = eff_lost[idx] ||
            s_lost ||
            !sqlite_affinities_provably_same(eff_aff[idx], s_aff)
          if col_needs_plus {
            if !need_plus[idx] {
              need_plus[idx] = true
              changed = true
            }
            if !eff_lost[idx] {
              eff_lost[idx] = true
              changed = true
            }
            match eff_aff[idx] {
              Unknown => ()
              _ => {
                eff_aff[idx] = Unknown
                changed = true
              }
            }
          }
        }
        if !changed {
          break
        }
      }
      for idx in 0..<k {
        let (_, scid) = self_ref.columns[idx]
        match step_stage.source_cols.get(scid) {
          Some(info) =>
            step_stage.source_cols.set(scid, {
              ..info,
              affinity_prov: eff_aff[idx],
              lost_affinity: eff_lost[idx],
            })
          None => ()
        }
      }
    }
  }
  // Enforce SQLite `lost_affinity` guards on ALL `step` expressions (both closed AND open-wildcard
  // `loop`s, so an open `loop` joining a `lost_affinity` helper CTE cannot bypass the check).
  if self.dialect == Sqlite {
    for cid in step_compute_order {
      match step_stage.stage_computes.get(cid) {
        Some(comp) =>
          match
            self.check_sqlite_lost_affinity_expr(
              step_stage,
              comp.expr,
              comp.span,
            ) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
        None => ()
      }
    }
    for pred in step_stage.wheres {
      match self.check_sqlite_lost_affinity_expr(step_stage, pred, pred.span) {
        Ok(_) => ()
        Err(e) => return Err(e)
      }
    }
    for cond in join_cond_exprs {
      match self.check_sqlite_lost_affinity_expr(step_stage, cond, cond.span) {
        Ok(_) => ()
        Err(e) => return Err(e)
      }
    }
  }
  // Render `step_select` as a single flat SQL `SELECT`.
  let (step_select_raw, _, _) = match
    self.render_stage_select(
      step_stage,
      step_select_cids,
      false,
      false,
      false,
      false,
      None,
      span,
    ) {
    Ok(t) => t
    Err(e) => return Err(e)
  }
  // Detect any unmaterialized `SString` in `step` (including `JOIN ON` predicates, N1).
  let mut step_has_unmat_ss = stage_projects_sstring(
    step_stage, step_select_cids, span,
  )
  if !step_has_unmat_ss {
    for cond in join_cond_exprs {
      if expr_contains_sstring(cond, step_stage.stage_computes, []) {
        step_has_unmat_ss = true
        break
      }
    }
  }
  if is_open {
    return Ok((base_select_raw, step_select_raw, [None], step_has_unmat_ss))
  }
  if base_select_raw.items.length() != k || step_select_raw.items.length() != k {
    return Err(
      SqlError::new(
        InvalidIr,
        "`loop` arm projection length mismatch (expected \{k} column(s))",
        span,
      ),
    )
  }
  let final_base_items : Array[SqlSelectItem] = []
  let final_step_items : Array[SqlSelectItem] = []
  let out_pos_cols : Array[CtePosCol?] = []
  for idx in 0..<k {
    let pcol = match base_pos_cols[idx] {
      Some(p) => p
      None =>
        return Err(
          SqlError::new(
            InvalidIr,
            "missing physical column name for `loop` base column \{idx}",
            span,
          ),
        )
    }
    if need_plus[idx] {
      let q_phys = match self.quote_ident(pcol.phys_name, span) {
        Ok(q) => q
        Err(e) => return Err(e)
      }
      match self.budget.charge_bytes(3, span) {
        Ok(_) => ()
        Err(e) => return Err(e)
      }
      match self.budget.charge_bytes(3, span) {
        Ok(_) => ()
        Err(e) => return Err(e)
      }
      final_base_items.push(
        wrap_select_item_unary_plus(base_select_raw.items[idx], Some(q_phys)),
      )
      match step_select_raw.items[idx] {
        Expr(expr_sql, _) =>
          final_step_items.push(Expr("+(" + expr_sql + ")", None))
        other => final_step_items.push(other)
      }
    } else {
      final_base_items.push(base_select_raw.items[idx])
      match step_select_raw.items[idx] {
        Expr(expr_sql, _) => final_step_items.push(Expr(expr_sql, None))
        other => final_step_items.push(other)
      }
    }
    out_pos_cols.push(
      Some({
        phys_name: pcol.phys_name,
        projected_with_wildcard_same_name: false,
        lost_affinity: eff_lost[idx],
        affinity_prov: eff_aff[idx],
        // Every column of a SQLite `WITH RECURSIVE` CTE carries a non-NULL table-like
        // collation (Arm 0's collation if present, otherwise `BINARY`).
        collation_prov: HasCollation,
      }),
    )
  }
  Ok(
    (
      { ..base_select_raw, items: final_base_items, },
      { ..step_select_raw, items: final_step_items, },
      out_pos_cols,
      step_has_unmat_ss,
    ),
  )
}
