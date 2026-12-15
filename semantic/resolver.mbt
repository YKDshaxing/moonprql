///|
/// Lexical scope environment mapping identifiers and submodules to bindings.
priv struct Env {
  bindings : Map[String, Binding]
  modules : Map[String, Env]
  parent : Env?
}

///|
/// Lazy expression thunk capturing call-site lexical environment and active
/// recursion guards (`active_calls`, `active_vars`) to prevent false recursion
/// errors on nested calls such as `add (add 1 2) 3`.
priv struct BoundExpr {
  expr : @syntax.Expr
  env : Env
  active_calls : Array[Int32]
  active_vars : Array[Int32]
}

///|
/// Symbol binding stored inside an `Env`.
priv enum Binding {
  Var(Int32, String, @syntax.Expr, @syntax.VarKind, Env, @syntax.Span)
  Func(
    Int32,
    String,
    Array[@syntax.FuncParam],
    Array[@syntax.FuncParam],
    String?,
    @syntax.Expr,
    Env,
  )
  Param(BoundExpr)
  CurrentRelation
  TypeDef(Int32, String, @syntax.TypeExpr, Env, @syntax.Span)
  Import(Int32, Array[String], Env, @syntax.Span)
}

///|
/// Unified lookup result after following lexical scopes, modules, imports, and `std.*`.
priv enum ResolvedBinding {
  User(Binding)
  StdBuiltin(BuiltinSpec)
  StdTransform(String)
  StdCast
  StdType(ExpectedParamType)
  StdModule(Array[String])
  Module(Env)
}

///|
/// Active evaluation context tracking lexical environment and cycle-detection stacks.
priv struct EvalCtx {
  env : Env
  active_calls : Array[Int32]
  active_vars : Array[Int32]
}

///|
/// Lazy named argument thunk captured during partial application of a built-in transform.
priv struct BoundNamedArg {
  name : String
  expr : @syntax.Expr
  ctx : EvalCtx
  span : @syntax.Span
}

///|
/// Unified internal callable value supporting curried / partially-applied user functions,
/// lambdas, `std.*` builtins, `std.as` casts, and built-in relational transforms.
priv enum Callable {
  /// `(bid, fname, decl_env, bound_env, remaining_pos, remaining_named, return_ty, body)`
  UserClosure(
    Int32,
    String,
    Env,
    Env,
    Array[@syntax.FuncParam],
    Array[@syntax.FuncParam],
    String?,
    @syntax.Expr,
  )
  StdBuiltinPartial(BuiltinSpec, Array[BoundExpr])
  StdCastPartial(Array[BoundExpr])
  StdTransformPartial(String, Array[BoundExpr], Array[BoundNamedArg])
}

///|
/// Tracks the source behind an unknown-schema wildcard `cid` so downstream column
/// materialization preserves exact lineage through tables, set operations, and loops.
priv enum WildcardOrigin {
  Table(Int32, Int32)
  SetOpWildcard(@rq.SetOpKind, Int32, Int32)
  LoopWildcard(Int32, Int32, Int32)
}

///|
/// Active relational pipeline state mutated as transforms are lowered.
priv struct PipelineState {
  transforms : Array[@rq.Transform]
  mut frame : Frame
  mut in_window : Bool
  mut sort_mutated_in_window : Bool
  mut sql_sort : Array[@rq.ColumnSort]
  mut window_entry_sql_sort : Array[@rq.ColumnSort]
  mut reset_window_sort_anchor : Bool
}

///|
/// Expression lowering context governing column visibility, aggregation rules,
/// window hoisting, and `join` condition disambiguation.
priv enum ExprMode {
  PureScalar
  Row(Bool, Bool)
  Aggregate(Array[Int32])
  InsideAggregate
  Join(Frame, Frame)
}

///|
/// Lowered expression plus optional atomic window metadata when the expression is
/// a single top-level window (or promoted aggregate) call.
priv struct LoweredExpr {
  expr : @rq.Expr
  atomic_window : @rq.Window?
}

///|
/// Opt-in semantic resolution policy flags controlling strictness and extensions
/// while keeping PRQL 0.13.14-compatible defaults.
/// Prefer constructing via `{ ..SemanticPolicy::default(), ... }` for forward stability.
#derive(Eq, Debug)
pub(all) struct SemanticPolicy {
  /// When `true`, reject duplicate output aliases in the same `select`, `derive`, or `aggregate` stage.
  strict_duplicate_aliases : Bool
  /// When `true`, reject calls whose function body has a statically known type incompatible with its declared return type.
  strict_return_types : Bool
  /// When `true`, preserve explicit `ROWS`/`RANGE`/`rolling`/`expanding` frames on `std.first`/`std.last`
  /// instead of omitting them per `prqlc 0.13.14`.
  first_last_explicit_frames : Bool
}

///|
/// Default semantic policy matching PRQL 0.13.14 compatibility defaults.
pub fn SemanticPolicy::default() -> SemanticPolicy {
  {
    strict_duplicate_aliases: false,
    strict_return_types: false,
    first_last_explicit_frames: false,
  }
}

///|
/// Combined semantic resolution limits and opt-in policy flags.
/// Prefer constructing via `{ ..ResolveOptions::default(), ... }` for forward stability.
#derive(Eq, Debug)
pub(all) struct ResolveOptions {
  limits : @rq.CompileLimits
  policy : SemanticPolicy
}

///|
/// Default semantic resolution options (`CompileLimits::default()` + `SemanticPolicy::default()`).
pub fn ResolveOptions::default() -> ResolveOptions {
  { limits: @rq.CompileLimits::default(), policy: SemanticPolicy::default(), }
}

///|
/// Global semantic resolution state producing a single `@rq.Query`.
priv struct Resolver {
  limits : @rq.CompileLimits
  policy : SemanticPolicy
  tables : Array[@rq.TableDecl]
  columns : Array[@rq.ColumnMeta]
  mut next_table_ref_id : Int32
  mut next_binding_id : Int32
  mut call_depth : Int32
  mut eval_depth : Int32
  mut expansion_steps : Int32
  mut cte_count : Int32
  extern_table_cache : Map[String, Int32]
  cached_tables : Map[Int32, Int32]
  table_ref_columns : Map[Int32, Array[(@rq.RelationColumn, Int32)]]
  tref_col_cache : Map[Int32, Map[String, Int32]]
  wildcard_origins : Map[Int32, WildcardOrigin]
  wildcard_col_cache : Map[Int32, Map[String, Int32]]
  mut derive_wildcard_refs : Map[Int32, Bool]?
  // Inner projection cid -> original partition key cid for open group outputs.
  open_group_keys : Map[Int32, Int32]
  registered_type_defs : Array[
    (Int32, String, @syntax.TypeExpr, Env, @syntax.Span),
  ]
  resolved_types : Map[Int32, ExpectedParamType]
}

///|
fn Env::new(parent : Env?) -> Env {
  { bindings: Map([]), modules: Map([]), parent, }
}

///|
fn Env::lookup(self : Env, parts : Array[String]) -> Binding? {
  if parts.is_empty() {
    return None
  }
  if parts.length() == 1 {
    let name = parts[0]
    let mut cur : Env? = Some(self)
    while true {
      match cur {
        Some(e) =>
          match e.bindings.get(name) {
            Some(b) => return Some(b)
            None => cur = e.parent
          }
        None => return None
      }
    }
    return None
  }
  let head = parts[0]
  let mut cur : Env? = Some(self)
  while true {
    match cur {
      Some(e) =>
        match e.modules.get(head) {
          Some(sub) => {
            let mut m = sub
            let mut ok = true
            for i in 1..<(parts.length() - 1) {
              match m.modules.get(parts[i]) {
                Some(next_m) => m = next_m
                None => {
                  ok = false
                  break
                }
              }
            }
            if ok {
              match m.bindings.get(parts[parts.length() - 1]) {
                Some(b) => return Some(b)
                None => ()
              }
            }
            cur = e.parent
          }
          None => cur = e.parent
        }
      None => return None
    }
  }
  None
}

///|
fn slice_parts_from(parts : Array[String], start : Int32) -> Array[String] {
  let out : Array[String] = []
  for i in start..<parts.length() {
    out.push(parts[i])
  }
  out
}

///|
fn parse_builtin_type_name(name : String) -> ExpectedParamType? {
  match name {
    "int" => Some(ExpInt)
    "float" => Some(ExpFloat)
    "text" => Some(ExpText)
    "bool" => Some(ExpBool)
    "date" => Some(ExpDate)
    "time" => Some(ExpTime)
    "timestamp" => Some(ExpTimestamp)
    "array" => Some(ExpArray(None))
    "range" => Some(ExpRange)
    "func" => Some(ExpFunc(None, None))
    "relation" => Some(ExpRelation)
    _ => None
  }
}

///|
fn resolve_std_path(parts : Array[String]) -> ResolvedBinding? {
  match parts {
    ["std"] => Some(StdModule(["std"]))
    ["std", "math"] => Some(StdModule(["std", "math"]))
    ["std", "text"] => Some(StdModule(["std", "text"]))
    ["std", "date"] => Some(StdModule(["std", "date"]))
    ["std", "as"] => Some(StdCast)
    ["std", tname] =>
      match lookup_transform_name(parts) {
        Some(tr) => Some(StdTransform(tr))
        None =>
          match lookup_builtin(parts) {
            Some(spec) => Some(StdBuiltin(spec))
            None =>
              match parse_builtin_type_name(tname) {
                Some(ty) => Some(StdType(ty))
                None => None
              }
          }
      }
    _ if parts.length() >= 2 && parts[0] == "std" =>
      match lookup_builtin(parts) {
        Some(spec) => Some(StdBuiltin(spec))
        None => None
      }
    _ => None
  }
}

///|
/// Resolve an identifier path through lexical scopes, modules, `import` aliases
/// (with cycle detection via `visited_imports` and `self.step`), and `std.*` symbols.
fn Resolver::resolve_env_lookup(
  self : Resolver,
  env : Env,
  parts : Array[String],
  span : @syntax.Span,
) -> Result[ResolvedBinding?, SemanticError] {
  self.resolve_env_lookup_inner(env, parts, span, [], true, false)
}

///|
fn Resolver::resolve_env_lookup_inner(
  self : Resolver,
  env : Env,
  parts : Array[String],
  span : @syntax.Span,
  visited_imports : Array[Int32],
  lexical : Bool,
  must_exist : Bool,
) -> Result[ResolvedBinding?, SemanticError] {
  if parts.is_empty() {
    return Ok(None)
  }
  let head = parts[0]
  let mut cur : Env? = Some(env)
  while cur is Some(e) {
    match e.modules.get(head) {
      Some(sub_env) =>
        if parts.length() == 1 {
          return Ok(Some(Module(sub_env)))
        } else {
          return self.resolve_env_lookup_inner(
            sub_env,
            slice_parts_from(parts, 1),
            span,
            visited_imports,
            false,
            must_exist,
          )
        }
      None => ()
    }
    match e.bindings.get(head) {
      Some(Import(bid, target_path, import_env, ispan)) => {
        let err_span = if span.len() > 0 { span } else { ispan }
        if visited_imports.contains(bid) {
          return Err(
            SemanticError::new(
              RecursionDetected,
              "cyclic import detected for `\{join_parts(target_path)}`",
              err_span,
            ),
          )
        }
        match self.step(err_span) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
        let next_visited = visited_imports.copy()
        next_visited.push(bid)
        match self.enter_eval_depth(err_span) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
        let target_res = self.resolve_env_lookup_inner(
          import_env, target_path, err_span, next_visited, true, true,
        )
        self.leave_eval_depth()
        let target = match target_res {
          Ok(res) => res
          Err(err) => return Err(err)
        }
        if parts.length() == 1 {
          return Ok(target)
        }
        let rest = slice_parts_from(parts, 1)
        match target {
          Some(Module(sub_env)) => {
            match self.enter_eval_depth(span) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
            let sub_res = self.resolve_env_lookup_inner(
              sub_env, rest, span, next_visited, false, must_exist,
            )
            self.leave_eval_depth()
            return sub_res
          }
          Some(StdModule(prefix)) => {
            let full = prefix.copy()
            for seg in rest {
              full.push(seg)
            }
            match resolve_std_path(full) {
              Some(resolved) => return Ok(Some(resolved))
              None =>
                if must_exist {
                  return Err(
                    SemanticError::new(
                      UndefinedIdent,
                      "unknown imported name `\{join_parts(full)}`",
                      span,
                    ),
                  )
                } else {
                  return Ok(None)
                }
            }
          }
          _ =>
            if must_exist {
              return Err(
                SemanticError::new(
                  UndefinedIdent,
                  "unknown imported name `\{join_parts(parts)}`",
                  span,
                ),
              )
            } else {
              return Ok(None)
            }
        }
      }
      Some(other) =>
        if parts.length() == 1 {
          return Ok(Some(User(other)))
        } else if must_exist {
          return Err(
            SemanticError::new(
              UndefinedIdent,
              "unknown imported name `\{join_parts(parts)}`",
              span,
            ),
          )
        } else {
          return Ok(None)
        }
      None => ()
    }
    if lexical {
      cur = e.parent
    } else {
      break
    }
  }
  if lexical && head == "std" {
    match resolve_std_path(parts) {
      Some(resolved) => return Ok(Some(resolved))
      None => ()
    }
  }
  if must_exist {
    Err(
      SemanticError::new(
        UndefinedIdent,
        "unknown imported name `\{join_parts(parts)}`",
        span,
      ),
    )
  } else {
    Ok(None)
  }
}

///|
fn Resolver::new(
  limits : @rq.CompileLimits,
  policy : SemanticPolicy,
) -> Resolver {
  {
    limits,
    policy,
    tables: [],
    columns: [],
    next_table_ref_id: 0,
    next_binding_id: 0,
    call_depth: 0,
    eval_depth: 0,
    expansion_steps: 0,
    cte_count: 0,
    extern_table_cache: Map([]),
    cached_tables: Map([]),
    table_ref_columns: Map([]),
    tref_col_cache: Map([]),
    wildcard_origins: Map([]),
    wildcard_col_cache: Map([]),
    derive_wildcard_refs: None,
    open_group_keys: Map([]),
    registered_type_defs: [],
    resolved_types: Map([]),
  }
}

///|
fn Resolver::step(
  self : Resolver,
  span : @syntax.Span,
) -> Result[Unit, SemanticError] {
  self.expansion_steps += 1
  if self.expansion_steps > self.limits.max_expansion_steps {
    return Err(
      SemanticError::new(
        ExpansionStepsExceeded,
        "expansion step count exceeds limit of \{self.limits.max_expansion_steps}",
        span,
        hint="simplify recursive or exponential macro/join expansions, or raise CompileLimits::max_expansion_steps",
      ),
    )
  }
  Ok(())
}

///|
fn Resolver::enter_call(
  self : Resolver,
  span : @syntax.Span,
) -> Result[Unit, SemanticError] {
  self.call_depth += 1
  if self.call_depth > self.limits.max_call_depth {
    self.call_depth -= 1
    return Err(
      SemanticError::new(
        CallDepthExceeded,
        "function call depth exceeds limit of \{self.limits.max_call_depth}",
        span,
      ),
    )
  }
  Ok(())
}

///|
fn Resolver::leave_call(self : Resolver) -> Unit {
  if self.call_depth > 0 {
    self.call_depth -= 1
  }
}

///|
const HARD_MAX_SEMANTIC_EVAL_DEPTH : Int32 = 256

///|
fn Resolver::effective_eval_depth_limit(self : Resolver) -> Int32 {
  let cfg = self.limits.parse.max_parse_depth
  if cfg <= 0 {
    0
  } else if cfg > HARD_MAX_SEMANTIC_EVAL_DEPTH {
    HARD_MAX_SEMANTIC_EVAL_DEPTH
  } else {
    cfg
  }
}

///|
fn Resolver::enter_eval_depth(
  self : Resolver,
  span : @syntax.Span,
) -> Result[Unit, SemanticError] {
  let max_d = self.effective_eval_depth_limit()
  self.eval_depth += 1
  if self.eval_depth > max_d {
    self.eval_depth -= 1
    return Err(
      SemanticError::new(
        ExpansionStepsExceeded,
        "semantic expression/type expansion nesting depth exceeds limit of \{max_d}",
        span,
        hint="simplify deeply chained variable or type expansions",
      ),
    )
  }
  Ok(())
}

///|
fn Resolver::leave_eval_depth(self : Resolver) -> Unit {
  if self.eval_depth > 0 {
    self.eval_depth -= 1
  }
}

///|
fn Resolver::alloc_binding_id(self : Resolver) -> Int32 {
  let id = self.next_binding_id
  self.next_binding_id += 1
  id
}

///|
fn Resolver::alloc_table_ref_id(self : Resolver) -> Int32 {
  let id = self.next_table_ref_id
  self.next_table_ref_id += 1
  id
}

///|
fn Resolver::alloc_column(
  self : Resolver,
  name : String?,
  origin : @rq.ColumnOrigin,
  span : @syntax.Span,
) -> Result[Int32, SemanticError] {
  match self.step(span) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let cid : Int32 = self.columns.length()
  self.columns.push({ id: cid, name, origin, span, })
  Ok(cid)
}

///|
fn Resolver::register_table(
  self : Resolver,
  name : String?,
  relation : @rq.Relation,
  prefer_cte : Bool,
  span : @syntax.Span,
) -> Result[Int32, SemanticError] {
  let is_extern = match relation.kind {
    ExternRef(_) => true
    _ => false
  }
  if !is_extern {
    self.cte_count += 1
    if self.cte_count > self.limits.max_cte_count {
      return Err(
        SemanticError::new(
          CteLimitExceeded,
          "CTE / derived table count exceeds limit of \{self.limits.max_cte_count}",
          span,
        ),
      )
    }
  }
  let tid : Int32 = self.tables.length()
  self.tables.push({ id: tid, name, relation, prefer_cte, })
  Ok(tid)
}

///|
fn Resolver::reserve_cte_table(
  self : Resolver,
  span : @syntax.Span,
) -> Result[Int32, SemanticError] {
  self.cte_count += 1
  if self.cte_count > self.limits.max_cte_count {
    return Err(
      SemanticError::new(
        CteLimitExceeded,
        "CTE / derived table count exceeds limit of \{self.limits.max_cte_count}",
        span,
      ),
    )
  }
  let tid : Int32 = self.tables.length()
  let placeholder_rel : @rq.Relation = {
    kind: Pipeline([]),
    columns: [],
    span,
  }
  self.tables.push({
    id: tid,
    name: None,
    relation: placeholder_rel,
    prefer_cte: true,
  })
  Ok(tid)
}

///|
fn join_parts(parts : Array[String]) -> String {
  let sb = StringBuilder()
  for i in 0..<parts.length() {
    if i > 0 {
      sb.write_char('.')
    }
    sb.write_string(parts[i])
  }
  sb.to_string()
}

///|
fn Resolver::get_or_create_extern_table(
  self : Resolver,
  parts : Array[String],
  span : @syntax.Span,
) -> Result[Int32, SemanticError] {
  let key = join_parts(parts)
  match self.extern_table_cache.get(key) {
    Some(tid) => Ok(tid)
    None => {
      let short_name = if parts.is_empty() {
        None
      } else {
        Some(parts[parts.length() - 1])
      }
      let rel : @rq.Relation = {
        kind: ExternRef(parts),
        columns: [Wildcard],
        span,
      }
      match self.register_table(short_name, rel, false, span) {
        Ok(tid) => {
          self.extern_table_cache.set(key, tid)
          Ok(tid)
        }
        Err(e) => Err(e)
      }
    }
  }
}

///|
/// Instantiate a fresh `TableRef` (with unique `id`) and corresponding `Frame`
/// from an existing `TableDecl`.
fn Resolver::instantiate_table_ref(
  self : Resolver,
  tid : Int32,
  alias_name : String?,
  span : @syntax.Span,
) -> Result[(@rq.TableRef, Frame), SemanticError] {
  let decl = self.tables[tid]
  let tref_id = self.alloc_table_ref_id()
  let effective_alias = match alias_name {
    Some(a) => Some(a)
    None => decl.name
  }
  let ref_cols : Array[(@rq.RelationColumn, Int32)] = []
  let frame_cols : Array[FrameColumn] = []
  let col_cache : Map[String, Int32] = Map([])
  let shadowed_keys : Array[(String, Int32)] = []
  let projected = match decl.relation.kind {
    Pipeline(trs) if trs.last() is Some(Select(cids)) => cids
    _ => []
  }
  for i, rel_col in decl.relation.columns {
    match rel_col {
      Single(col_name) => {
        let cname = match col_name {
          Some(n) => n
          None => ""
        }
        let cid = match
          self.alloc_column(col_name, TableColumn(tid, tref_id, cname), span) {
          Ok(c) => c
          Err(e) => return Err(e)
        }
        ref_cols.push((Single(col_name), cid))
        frame_cols.push(Single(col_name, cid, effective_alias))
        match col_name {
          Some(n) =>
            if projected.get(i) is Some(source_cid) &&
              self.open_group_keys.contains(source_cid) {
              shadowed_keys.push((n, cid))
            } else {
              col_cache.set(n, cid)
            }
          None => ()
        }
      }
      Wildcard => {
        let wc_cid = match
          self.alloc_column(None, TableWildcard(tid, tref_id), span) {
          Ok(c) => c
          Err(e) => return Err(e)
        }
        ref_cols.push((Wildcard, wc_cid))
        frame_cols.push(All(effective_alias, tid, tref_id, wc_cid))
        self.wildcard_origins.set(wc_cid, Table(tid, tref_id))
      }
    }
  }
  self.table_ref_columns.set(tref_id, ref_cols)
  self.tref_col_cache.set(tref_id, col_cache)
  // Keep each derived slot in the positional schema. References by name use
  // the original key from the wildcard, just as they did in the declaration.
  for (name, projected_cid) in shadowed_keys {
    match self.materialize_table_ref_column(tid, tref_id, name, span) {
      Ok(key_cid) => self.open_group_keys.set(projected_cid, key_cid)
      Err(e) => return Err(e)
    }
  }
  let tref : @rq.TableRef = {
    id: tref_id,
    source: tid,
    columns: ref_cols,
    name: effective_alias,
  }
  let frame : Frame = {
    columns: frame_cols,
    inputs: [
      { alias_name: effective_alias, table_id: tid, table_ref_id: tref_id, },
    ],
    sort: [],
    partition: [],
    window_frame: None,
  }
  Ok((tref, frame))
}

///|
/// Materialize a column name on demand from a wildcard `cid` (`Table`, `SetOp`, or `Loop`),
/// deduplicating per `(table_ref_id, col_name)` or `(wildcard_cid, col_name)`.
/// Never adds the materialized column to any post-join `Frame.columns`.
fn Resolver::materialize_wildcard_column(
  self : Resolver,
  tid : Int32,
  tref_id : Int32,
  wc_cid : Int32,
  col_name : String,
  span : @syntax.Span,
) -> Result[Int32, SemanticError] {
  match self.wildcard_origins.get(wc_cid) {
    Some(Table(origin_tid, origin_tref_id)) =>
      self.materialize_table_ref_column(
        origin_tid, origin_tref_id, col_name, span,
      )
    Some(SetOpWildcard(kind, left_wc, right_wc)) => {
      let cache = match self.wildcard_col_cache.get(wc_cid) {
        Some(m) => m
        None => {
          let m : Map[String, Int32] = Map([])
          self.wildcard_col_cache.set(wc_cid, m)
          m
        }
      }
      match cache.get(col_name) {
        Some(existing) => Ok(existing)
        None => {
          let left_cid = match
            self.materialize_wildcard_column(
              tid, tref_id, left_wc, col_name, span,
            ) {
            Ok(c) => c
            Err(e) => return Err(e)
          }
          let right_cid = match
            self.materialize_wildcard_column(
              tid, tref_id, right_wc, col_name, span,
            ) {
            Ok(c) => c
            Err(e) => return Err(e)
          }
          let out_cid = match
            self.alloc_column(
              Some(col_name),
              SetOp(kind, left_cid, right_cid),
              span,
            ) {
            Ok(c) => c
            Err(e) => return Err(e)
          }
          cache.set(col_name, out_cid)
          Ok(out_cid)
        }
      }
    }
    Some(LoopWildcard(loop_tref_id, init_wc, step_wc)) => {
      let cache = match self.wildcard_col_cache.get(wc_cid) {
        Some(m) => m
        None => {
          let m : Map[String, Int32] = Map([])
          self.wildcard_col_cache.set(wc_cid, m)
          m
        }
      }
      match cache.get(col_name) {
        Some(existing) => Ok(existing)
        None => {
          let init_cid = match
            self.materialize_wildcard_column(
              tid, tref_id, init_wc, col_name, span,
            ) {
            Ok(c) => c
            Err(e) => return Err(e)
          }
          let step_cid = match
            self.materialize_wildcard_column(
              tid, tref_id, step_wc, col_name, span,
            ) {
            Ok(c) => c
            Err(e) => return Err(e)
          }
          let out_cid = match
            self.alloc_column(Some(col_name), LoopCol(init_cid, step_cid), span) {
            Ok(c) => c
            Err(e) => return Err(e)
          }
          cache.set(col_name, out_cid)
          match self.tref_col_cache.get(loop_tref_id) {
            Some(tcache) => tcache.set(col_name, out_cid)
            None => {
              let tcache : Map[String, Int32] = Map([])
              tcache.set(col_name, out_cid)
              self.tref_col_cache.set(loop_tref_id, tcache)
            }
          }
          match self.table_ref_columns.get(loop_tref_id) {
            Some(cols) => cols.push((Single(Some(col_name)), out_cid))
            None => ()
          }
          Ok(out_cid)
        }
      }
    }
    None => self.materialize_table_ref_column(tid, tref_id, col_name, span)
  }
}

///|
fn Resolver::materialize_table_ref_column(
  self : Resolver,
  tid : Int32,
  tref_id : Int32,
  col_name : String,
  span : @syntax.Span,
) -> Result[Int32, SemanticError] {
  let cache = match self.tref_col_cache.get(tref_id) {
    Some(m) => m
    None => {
      let m : Map[String, Int32] = Map([])
      self.tref_col_cache.set(tref_id, m)
      m
    }
  }
  match cache.get(col_name) {
    Some(existing) => Ok(existing)
    None => {
      let cid = match
        self.alloc_column(
          Some(col_name),
          TableColumn(tid, tref_id, col_name),
          span,
        ) {
        Ok(c) => c
        Err(e) => return Err(e)
      }
      cache.set(col_name, cid)
      match self.table_ref_columns.get(tref_id) {
        Some(cols) => cols.push((Single(Some(col_name)), cid))
        None => ()
      }
      Ok(cid)
    }
  }
}

///|
/// Parse and resolve PRQL source text into a Relational Query IR using default limits.
pub fn resolve(source : String) -> Result[@rq.Query, SemanticError] {
  resolve_with_limits(source, @rq.CompileLimits::default())
}

///|
/// Parse and resolve PRQL source text into a Relational Query IR using explicit limits.
pub fn resolve_with_limits(
  source : String,
  limits : @rq.CompileLimits,
) -> Result[@rq.Query, SemanticError] {
  match @syntax.parse_with_limits(source, limits.parse) {
    Ok(program) => resolve_program(program, limits~)
    Err(err) => Err(SemanticError::from_syntax_error(err))
  }
}

///|
/// Parse and resolve PRQL source text into a Relational Query IR using explicit limits and policy.
pub fn resolve_with_options(
  source : String,
  options : ResolveOptions,
) -> Result[@rq.Query, SemanticError] {
  match @syntax.parse_with_limits(source, options.limits.parse) {
    Ok(program) => resolve_program_with_options(program, options)
    Err(err) => Err(SemanticError::from_syntax_error(err))
  }
}

///|
const HARD_MAX_AST_DEPTH : Int32 = 512

///|
const HARD_MAX_TRAVERSAL_STEPS : Int32 = 500_000

///|
priv enum PlDepthWork {
  StmtWork(@syntax.Stmt, Int32)
  ExprWork(@syntax.Expr, Int32)
  TypeWork(@syntax.TypeExpr, Int32)
}

///|
fn charge_pl_step(
  steps_ref : Array[Int32],
  span : @syntax.Span,
) -> Result[Unit, SemanticError] {
  steps_ref[0] += 1
  if steps_ref[0] > HARD_MAX_TRAVERSAL_STEPS {
    return Err(
      SemanticError::new(
        ExpansionStepsExceeded,
        "AST traversal exceeds safety budget of \{HARD_MAX_TRAVERSAL_STEPS} visited nodes",
        span,
      ),
    )
  }
  Ok(())
}

///|
/// Iterative O(N) structural AST height guard (N = expanded visited nodes, bounded
/// by `HARD_MAX_TRAVERSAL_STEPS`, charged on push so wide hand-constructed nodes
/// cannot overshoot the workstack budget) protecting `resolve_program*`.
fn validate_program_ast_depth(
  program : @syntax.Program,
  configured_limit : Int32,
) -> Result[Unit, SemanticError] {
  let max_depth = if configured_limit <= 0 {
    0
  } else if configured_limit > HARD_MAX_AST_DEPTH {
    HARD_MAX_AST_DEPTH
  } else {
    configured_limit
  }
  let stack : Array[PlDepthWork] = []
  let steps_ref : Array[Int32] = [0]
  let push_work = fn(
    item : PlDepthWork,
    span : @syntax.Span,
  ) -> Result[Unit, SemanticError] {
    match charge_pl_step(steps_ref, span) {
      Ok(_) => {
        stack.push(item)
        Ok(())
      }
      Err(e) => Err(e)
    }
  }
  let mut i = program.stmts.length() - 1
  while i >= 0 {
    match push_work(StmtWork(program.stmts[i], 1), program.span) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
    i -= 1
  }
  while !stack.is_empty() {
    match stack.pop() {
      None => break
      Some(StmtWork(stmt, d)) => {
        if d > max_depth {
          return Err(
            SemanticError::new(
              SyntaxError,
              "AST nesting depth exceeds limit of \{max_depth}",
              stmt.span,
            ),
          )
        }
        for ann in stmt.annotations {
          match push_work(ExprWork(ann.expr, d + 1), stmt.span) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
        }
        match stmt.kind {
          PrqlHeader(args) =>
            for na in args {
              match push_work(ExprWork(na.value, d + 1), stmt.span) {
                Ok(_) => ()
                Err(e) => return Err(e)
              }
            }
          VarDef(_, expr, _) | Query(expr) =>
            match push_work(ExprWork(expr, d + 1), stmt.span) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
          ModuleDef(_, body) => {
            let mut j = body.length() - 1
            while j >= 0 {
              match push_work(StmtWork(body[j], d + 1), stmt.span) {
                Ok(_) => ()
                Err(e) => return Err(e)
              }
              j -= 1
            }
          }
          TypeDef(_, ty) =>
            match push_work(TypeWork(ty, d + 1), stmt.span) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
          Import(_, _) => ()
        }
      }
      Some(TypeWork(ty, d)) => {
        if d > max_depth {
          return Err(
            SemanticError::new(
              SyntaxError,
              "AST nesting depth exceeds limit of \{max_depth}",
              ty.span,
            ),
          )
        }
        match ty.kind {
          Named(_) => ()
          Tuple(fields) =>
            for f in fields {
              match f {
                Single(_, fty) =>
                  match push_work(TypeWork(fty, d + 1), ty.span) {
                    Ok(_) => ()
                    Err(e) => return Err(e)
                  }
                Wildcard => ()
              }
            }
          Array(Some(elem)) =>
            match push_work(TypeWork(elem, d + 1), ty.span) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
          Array(None) => ()
          Func(params_opt, ret_opt) => {
            match params_opt {
              Some(ps) =>
                for p in ps {
                  match push_work(TypeWork(p, d + 1), ty.span) {
                    Ok(_) => ()
                    Err(e) => return Err(e)
                  }
                }
              None => ()
            }
            match ret_opt {
              Some(r) =>
                match push_work(TypeWork(r, d + 1), ty.span) {
                  Ok(_) => ()
                  Err(e) => return Err(e)
                }
              None => ()
            }
          }
        }
      }
      Some(ExprWork(expr, d)) => {
        if d > max_depth {
          return Err(
            SemanticError::new(
              SyntaxError,
              "AST nesting depth exceeds limit of \{max_depth}",
              expr.span,
            ),
          )
        }
        match expr.kind {
          Ident(_) | Literal(_) | Param(_) => ()
          FString(items) | SString(items) =>
            for item in items {
              match item {
                Literal(_) => ()
                Expr(inner, _) =>
                  match push_work(ExprWork(inner, d + 1), expr.span) {
                    Ok(_) => ()
                    Err(e) => return Err(e)
                  }
              }
            }
          Unary(_, inner) | Assign(_, inner) | Paren(inner) =>
            match push_work(ExprWork(inner, d + 1), expr.span) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
          Binary(_, lhs, rhs) => {
            match push_work(ExprWork(rhs, d + 1), expr.span) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
            match push_work(ExprWork(lhs, d + 1), expr.span) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
          }
          Range(start_opt, end_opt) => {
            match end_opt {
              Some(e) =>
                match push_work(ExprWork(e, d + 1), expr.span) {
                  Ok(_) => ()
                  Err(err) => return Err(err)
                }
              None => ()
            }
            match start_opt {
              Some(s) =>
                match push_work(ExprWork(s, d + 1), expr.span) {
                  Ok(_) => ()
                  Err(err) => return Err(err)
                }
              None => ()
            }
          }
          Tuple(items) | Array(items) | Pipeline(items) => {
            let mut j = items.length() - 1
            while j >= 0 {
              match push_work(ExprWork(items[j], d + 1), expr.span) {
                Ok(_) => ()
                Err(e) => return Err(e)
              }
              j -= 1
            }
          }
          FuncCall(callee, args, named_args) => {
            for na in named_args {
              match push_work(ExprWork(na.value, d + 1), expr.span) {
                Ok(_) => ()
                Err(e) => return Err(e)
              }
            }
            let mut j = args.length() - 1
            while j >= 0 {
              match push_work(ExprWork(args[j], d + 1), expr.span) {
                Ok(_) => ()
                Err(e) => return Err(e)
              }
              j -= 1
            }
            match push_work(ExprWork(callee, d + 1), expr.span) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
          }
          Func(pos_params, named_params, _, body) => {
            match push_work(ExprWork(body, d + 1), expr.span) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
            for p in named_params {
              match p.default_value {
                Some(dv) =>
                  match push_work(ExprWork(dv, d + 1), expr.span) {
                    Ok(_) => ()
                    Err(e) => return Err(e)
                  }
                None => ()
              }
            }
            for p in pos_params {
              match p.default_value {
                Some(dv) =>
                  match push_work(ExprWork(dv, d + 1), expr.span) {
                    Ok(_) => ()
                    Err(e) => return Err(e)
                  }
                None => ()
              }
            }
          }
          Case(branches) =>
            for br in branches {
              match push_work(ExprWork(br.value, d + 1), expr.span) {
                Ok(_) => ()
                Err(e) => return Err(e)
              }
              match push_work(ExprWork(br.condition, d + 1), expr.span) {
                Ok(_) => ()
                Err(e) => return Err(e)
              }
            }
        }
      }
    }
  }
  Ok(())
}

///|
fn charge_produced_rq_step(
  steps_ref : Array[Int32],
  span : @syntax.Span,
) -> Result[Unit, SemanticError] {
  steps_ref[0] += 1
  if steps_ref[0] > HARD_MAX_TRAVERSAL_STEPS {
    return Err(
      SemanticError::new(
        ExpansionStepsExceeded,
        "generated RQ traversal exceeds safety budget of \{HARD_MAX_TRAVERSAL_STEPS} visited nodes",
        span,
      ),
    )
  }
  Ok(())
}

///|
fn validate_produced_rq_expr_depth(
  root : @rq.Expr,
  max_depth : Int32,
  steps_ref : Array[Int32],
) -> Result[Unit, SemanticError] {
  match charge_produced_rq_step(steps_ref, root.span) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let stack : Array[(@rq.Expr, Int32)] = [(root, 1)]
  let push_expr = fn(
    expr : @rq.Expr,
    depth : Int32,
  ) -> Result[Unit, SemanticError] {
    match charge_produced_rq_step(steps_ref, expr.span) {
      Ok(_) => {
        stack.push((expr, depth))
        Ok(())
      }
      Err(e) => Err(e)
    }
  }
  while !stack.is_empty() {
    match stack.pop() {
      None => break
      Some((expr, d)) => {
        if d > max_depth {
          return Err(
            SemanticError::new(
              ExpansionStepsExceeded,
              "generated RQ expression nesting depth exceeds limit of \{max_depth}",
              expr.span,
              hint="simplify deeply chained variable or expression expansions",
            ),
          )
        }
        match expr.kind {
          ColumnRef(_) | Literal(_) | Param(_) => ()
          Unary(_, inner) | Cast(inner, _) =>
            match push_expr(inner, d + 1) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
          Binary(_, lhs, rhs) => {
            match push_expr(rhs, d + 1) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
            match push_expr(lhs, d + 1) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
          }
          BuiltinCall(_, args) | Array(args) => {
            let mut i = args.length() - 1
            while i >= 0 {
              match push_expr(args[i], d + 1) {
                Ok(_) => ()
                Err(e) => return Err(e)
              }
              i -= 1
            }
          }
          Case(branches, otherwise) => {
            match otherwise {
              Some(o) =>
                match push_expr(o, d + 1) {
                  Ok(_) => ()
                  Err(e) => return Err(e)
                }
              None => ()
            }
            for br in branches {
              let (cond, val) = br
              match push_expr(val, d + 1) {
                Ok(_) => ()
                Err(e) => return Err(e)
              }
              match push_expr(cond, d + 1) {
                Ok(_) => ()
                Err(e) => return Err(e)
              }
            }
          }
          SString(parts) | FString(parts) =>
            for part in parts {
              match part {
                Literal(_) => ()
                Expr(inner, _) =>
                  match push_expr(inner, d + 1) {
                    Ok(_) => ()
                    Err(e) => return Err(e)
                  }
              }
            }
          Range(start_opt, end_opt) => {
            match end_opt {
              Some(e) =>
                match push_expr(e, d + 1) {
                  Ok(_) => ()
                  Err(err) => return Err(err)
                }
              None => ()
            }
            match start_opt {
              Some(s) =>
                match push_expr(s, d + 1) {
                  Ok(_) => ()
                  Err(err) => return Err(err)
                }
              None => ()
            }
          }
        }
      }
    }
  }
  Ok(())
}

///|
fn validate_produced_rq_transforms_depth(
  transforms : Array[@rq.Transform],
  rel_span : @syntax.Span,
  max_depth : Int32,
  steps_ref : Array[Int32],
) -> Result[Unit, SemanticError] {
  for tr in transforms {
    match charge_produced_rq_step(steps_ref, rel_span) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
    match tr {
      Compute(comp) => {
        match validate_produced_rq_expr_depth(comp.expr, max_depth, steps_ref) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
        match comp.window {
          Some(win) =>
            match win.frame {
              Some(frame) => {
                match frame.start {
                  Some(s) =>
                    match
                      validate_produced_rq_expr_depth(s, max_depth, steps_ref) {
                      Ok(_) => ()
                      Err(e) => return Err(e)
                    }
                  None => ()
                }
                match frame.end {
                  Some(e) =>
                    match
                      validate_produced_rq_expr_depth(e, max_depth, steps_ref) {
                      Ok(_) => ()
                      Err(err) => return Err(err)
                    }
                  None => ()
                }
              }
              None => ()
            }
          None => ()
        }
      }
      Filter(pred) =>
        match validate_produced_rq_expr_depth(pred, max_depth, steps_ref) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
      Take(tk) => {
        match tk.range_start {
          Some(s) =>
            match validate_produced_rq_expr_depth(s, max_depth, steps_ref) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
          None => ()
        }
        match tk.range_end {
          Some(e) =>
            match validate_produced_rq_expr_depth(e, max_depth, steps_ref) {
              Ok(_) => ()
              Err(err) => return Err(err)
            }
          None => ()
        }
      }
      Join(_, _, cond, _) =>
        match validate_produced_rq_expr_depth(cond, max_depth, steps_ref) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
      From(_) | Select(_) | Aggregate(_, _) | Sort(_) | SetOp(_, _, _, _) => ()
    }
  }
  Ok(())
}

///|
fn validate_produced_rq_relation_depth(
  rel : @rq.Relation,
  max_depth : Int32,
  steps_ref : Array[Int32],
) -> Result[Unit, SemanticError] {
  match charge_produced_rq_step(steps_ref, rel.span) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  match rel.kind {
    ExternRef(_) => Ok(())
    Literal(_, rows) => {
      for row in rows {
        match charge_produced_rq_step(steps_ref, rel.span) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
        for cell in row {
          match validate_produced_rq_expr_depth(cell, max_depth, steps_ref) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
        }
      }
      Ok(())
    }
    SString(parts) => {
      for part in parts {
        match charge_produced_rq_step(steps_ref, rel.span) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
        match part {
          Literal(_) => ()
          Expr(inner, _) =>
            match validate_produced_rq_expr_depth(inner, max_depth, steps_ref) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
        }
      }
      Ok(())
    }
    Pipeline(transforms) | Loop(_, _, transforms) =>
      validate_produced_rq_transforms_depth(
        transforms,
        rel.span,
        max_depth,
        steps_ref,
      )
  }
}

///|
fn validate_produced_rq_depth(
  query : @rq.Query,
  configured_limit : Int32,
) -> Result[Unit, SemanticError] {
  let max_depth = if configured_limit <= 0 {
    0
  } else if configured_limit > HARD_MAX_AST_DEPTH {
    HARD_MAX_AST_DEPTH
  } else {
    configured_limit
  }
  let steps_ref : Array[Int32] = [0]
  match
    validate_produced_rq_relation_depth(query.relation, max_depth, steps_ref) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  for tbl in query.tables {
    match
      validate_produced_rq_relation_depth(tbl.relation, max_depth, steps_ref) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
  }
  for col in query.columns {
    match charge_produced_rq_step(steps_ref, col.span) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
    match col.origin {
      Computed(expr, _) =>
        match validate_produced_rq_expr_depth(expr, max_depth, steps_ref) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
      _ => ()
    }
  }
  Ok(())
}

///|
/// Resolve a parsed `@syntax.Program` AST into a Relational Query IR using explicit limits and policy.
pub fn resolve_program_with_options(
  program : @syntax.Program,
  options : ResolveOptions,
) -> Result[@rq.Query, SemanticError] {
  match
    validate_program_ast_depth(program, options.limits.parse.max_parse_depth) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let resolver = Resolver::new(options.limits, options.policy)
  let query = match resolver.resolve_program_inner(program) {
    Ok(q) => q
    Err(e) => return Err(e)
  }
  match
    validate_produced_rq_depth(query, options.limits.parse.max_parse_depth) {
    Ok(_) => Ok(query)
    Err(e) => Err(e)
  }
}

///|
/// Resolve a parsed `@syntax.Program` AST into a Relational Query IR.
pub fn resolve_program(
  program : @syntax.Program,
  limits? : @rq.CompileLimits,
) -> Result[@rq.Query, SemanticError] {
  let effective_limits = match limits {
    Some(l) => l
    None => @rq.CompileLimits::default()
  }
  resolve_program_with_options(program, {
    limits: effective_limits,
    policy: SemanticPolicy::default(),
  })
}

///|
fn Resolver::resolve_program_inner(
  self : Resolver,
  program : @syntax.Program,
) -> Result[@rq.Query, SemanticError] {
  let root_env = Env::new(None)
  let mut query_def = @rq.QueryDef::empty()
  for i, stmt in program.stmts {
    match stmt.kind {
      PrqlHeader(args) => {
        if i != 0 || !stmt.annotations.is_empty() {
          return Err(
            SemanticError::new(
              InvalidHeader,
              "the `prql` header is allowed only once, at the start of the program",
              stmt.span,
            ),
          )
        }
        match parse_prql_header(args, stmt.span) {
          Ok(updated) => query_def = updated
          Err(e) => return Err(e)
        }
      }
      VarDef(name, expr, var_kind) =>
        match self.register_var_def(root_env, name, expr, var_kind, stmt.span) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
      ModuleDef(mod_name, body_stmts) =>
        match self.register_module(root_env, mod_name, body_stmts, stmt.span) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
      TypeDef(type_name, ty_expr) =>
        match self.register_type_def(root_env, type_name, ty_expr, stmt.span) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
      Import(alias_opt, path) =>
        match self.register_import(root_env, alias_opt, path, stmt.span) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
      Query(expr) =>
        match self.register_var_def(root_env, "main", expr, Into, stmt.span) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
    }
  }
  // Pass 2: eagerly validate all declared `type` definitions (cycles, unknown types, non-type targets)
  // with memoization by `bid` so deep acyclic alias chains resolve in O(N) steps.
  for td in self.registered_type_defs {
    let (bid, tname, ty_expr, def_env, _) = td
    if self.resolved_types.contains(bid) {
      continue
    }
    match self.resolve_type_expr(ty_expr, def_env, [bid]) {
      Ok(resolved) =>
        self.resolved_types.set(bid, ExpAlias(bid, tname, resolved))
      Err(e) => return Err(e)
    }
  }
  let (main_id, query_expr, main_env) = match
    self.resolve_env_lookup(root_env, ["main"], program.span) {
    Ok(Some(User(Var(id, _, expr, _, venv, _)))) => (id, expr, venv)
    Ok(Some(_)) =>
      return Err(
        SemanticError::new(
          InvalidArgument,
          "the `main` declaration must be a relation",
          program.span,
        ),
      )
    Ok(None) =>
      return Err(
        SemanticError::new(
          MissingQuery,
          "program contains no main query pipeline",
          program.span,
          hint="add a query starting with `from <table>`",
        ),
      )
    Err(e) => return Err(e)
  }
  let ctx : EvalCtx = {
    env: main_env,
    active_calls: [],
    active_vars: [main_id],
  }
  let relation = match self.resolve_relation_expr(query_expr, ctx) {
    Ok(r) => r
    Err(e) => return Err(e)
  }
  Ok({ def: query_def, tables: self.tables, columns: self.columns, relation, })
}

///|
fn parse_prql_header(
  args : Array[@syntax.NamedArg],
  stmt_span : @syntax.Span,
) -> Result[@rq.QueryDef, SemanticError] {
  if args.is_empty() {
    return Err(
      SemanticError::new(
        InvalidHeader,
        "`prql` header directive must specify at least one attribute",
        stmt_span,
      ),
    )
  }
  let mut version = None
  let mut target = None
  let targets = supported_targets()
  for arg in args {
    match arg.name {
      "target" => {
        if target is Some(_) {
          return Err(
            SemanticError::new(
              InvalidHeader,
              "duplicate `target` attribute in `prql` header",
              arg.span,
            ),
          )
        }
        let target_str = match strip_parens(arg.value).kind {
          Ident(parts) => join_parts(parts)
          Literal(String(s)) | Literal(RawString(s)) => s
          _ =>
            return Err(
              SemanticError::new(
                InvalidHeader,
                "invalid `target` value in `prql` header; expected dialect path like `sql.postgres`",
                arg.value.span,
              ),
            )
        }
        if !targets.contains(target_str) {
          let sb = StringBuilder()
          sb.write_string("supported targets: ")
          for idx in 0..<targets.length() {
            if idx > 0 {
              sb.write_string(", ")
            }
            sb.write_string(targets[idx])
          }
          return Err(
            SemanticError::new(
              UnknownTarget,
              "unknown target dialect `\{target_str}`",
              arg.value.span,
              hint=sb.to_string(),
            ),
          )
        }
        target = Some(target_str)
      }
      "version" => {
        if version is Some(_) {
          return Err(
            SemanticError::new(
              InvalidHeader,
              "duplicate `version` attribute in `prql` header",
              arg.span,
            ),
          )
        }
        let ver_str = match strip_parens(arg.value).kind {
          Literal(String(s)) | Literal(RawString(s)) => s
          _ =>
            return Err(
              SemanticError::new(
                InvalidHeader,
                "invalid `version` value in `prql` header; expected string literal like `\"0.13\"`",
                arg.value.span,
              ),
            )
        }
        match matches_prql_version_req(ver_str) {
          Some(true) => ()
          Some(false) =>
            return Err(
              SemanticError::new(
                InvalidHeader,
                "PRQL 0.13.14 does not satisfy version requirement `\{ver_str}`",
                arg.value.span,
              ),
            )
          None =>
            return Err(
              SemanticError::new(
                InvalidHeader,
                "invalid PRQL version requirement `\{ver_str}`",
                arg.value.span,
              ),
            )
        }
        version = Some(ver_str)
      }
      other =>
        return Err(
          SemanticError::new(
            InvalidHeader,
            "unknown `prql` header attribute `\{other}`",
            arg.span,
            hint="supported header attributes are `target` and `version`",
          ),
        )
    }
  }
  Ok({ version, target, other: [], })
}

///|
/// A missing component compares equal for an exact or relational comparator.
/// Cargo treats a bare version as a caret comparator and a bare wildcard as
/// a requirement that can only appear on its own.
fn matches_prql_version_req(requirement : String) -> Bool? {
  let requirement = requirement.trim(chars=" ")
  if is_version_wildcard(requirement) {
    return Some(true)
  }
  let mut matches = true
  let mut count = 0
  for part in requirement.split(",") {
    count += 1
    if count > 32 {
      return None
    }
    match matches_prql_version_comparator(part.trim(chars=" ")) {
      Some(ok) => matches = matches && ok
      None => return None
    }
  }
  Some(matches)
}

///|
fn is_version_wildcard(part : StringView) -> Bool {
  part == "*" || part == "x" || part == "X"
}

///|
fn parse_version_number(part : StringView) -> UInt64? {
  if part.is_empty() || (part.length() > 1 && part.has_prefix("0")) {
    return None
  }
  let mut value = 0UL
  for digit in part {
    if digit < '0' || digit > '9' {
      return None
    }
    let n = (digit.to_int() - '0'.to_int()).to_uint64()
    if value > (18446744073709551615UL - n) / 10UL {
      return None
    }
    value = value * 10UL + n
  }
  Some(value)
}

///|
fn valid_version_identifiers(parts : StringView, prerelease~ : Bool) -> Bool {
  for ident in parts.split(".") {
    if ident.is_empty() {
      return false
    }
    let mut numeric = true
    for ch in ident {
      match ch {
        '0'..<='9' => ()
        'a'..<='z' | 'A'..<='Z' | '-' => numeric = false
        _ => return false
      }
    }
    if prerelease && numeric && ident.length() > 1 && ident.has_prefix("0") {
      return false
    }
  }
  true
}

///|
fn matches_prql_version_comparator(input : StringView) -> Bool? {
  let mut op = ""
  let mut version = input
  for prefix in [">=", "<=", ">", "<", "=", "~", "^"] {
    if input.strip_prefix(prefix) is Some(rest) {
      op = prefix
      version = rest.trim_start(chars=" ")
      break
    }
  }
  let (version, build) = match version.split_once("+") {
    Some((base, build)) => (base, Some(build))
    None => (version, None)
  }
  let (version, pre) = match version.split_once("-") {
    Some((base, pre)) => (base, Some(pre))
    None => (version, None)
  }
  let components = version.split(".").take(4).collect()
  guard components is [major_part, ..] else { return None }
  guard parse_version_number(major_part) is Some(major) else { return None }
  let mut minor = None
  let mut patch = None
  match components {
    [_] => ()
    [_, m] | [_, m, _] => {
      if !is_version_wildcard(m) {
        guard parse_version_number(m) is Some(n) else { return None }
        minor = Some(n)
      }
      if components is [_, _, p] && !is_version_wildcard(p) {
        guard minor is Some(_) && parse_version_number(p) is Some(n) else {
          return None
        }
        patch = Some(n)
      }
    }
    _ => return None
  }
  if (pre is Some(_) || build is Some(_)) && patch is None {
    return None
  }
  if pre is Some(p) && !valid_version_identifiers(p, prerelease=true) {
    return None
  }
  if build is Some(b) && !valid_version_identifiers(b, prerelease=false) {
    return None
  }
  // Compare against the stable PRQL 0.13.14 baseline. A stable release
  // sorts after every prerelease with the same version numbers.
  let major_cmp = 0UL.compare(major)
  let minor_cmp = 13UL.compare(minor.unwrap_or(13UL))
  let patch_cmp = 14UL.compare(patch.unwrap_or(14UL))
  let cmp = if major_cmp != 0 {
    major_cmp
  } else if minor_cmp != 0 {
    minor_cmp
  } else if patch_cmp != 0 {
    patch_cmp
  } else if pre is Some(_) {
    1
  } else {
    0
  }
  if op == "" &&
    (
      (components is [_, _, _] && patch is None) ||
      (components is [_, _] && minor is None)
    ) {
    op = "="
  }
  Some(
    match op {
      "=" => cmp == 0
      ">=" => cmp >= 0
      "<=" => cmp <= 0
      ">" => cmp > 0
      "<" => cmp < 0
      // For 0.13.14, caret and tilde both require matching any supplied
      // minor and meeting the lower version bound.
      _ => major_cmp == 0 && minor_cmp == 0 && cmp >= 0
    },
  )
}

///|
fn check_new_binding(
  env : Env,
  name : String,
  span : @syntax.Span,
) -> Result[Unit, SemanticError] {
  if env.bindings.contains(name) || env.modules.contains(name) {
    Err(
      SemanticError::new(
        InvalidArgument,
        "duplicate declaration of `\{name}` in the same scope",
        span,
      ),
    )
  } else {
    Ok(())
  }
}

///|
fn Resolver::register_var_def(
  self : Resolver,
  env : Env,
  name : String,
  expr : @syntax.Expr,
  var_kind : @syntax.VarKind,
  span : @syntax.Span,
) -> Result[Unit, SemanticError] {
  match check_new_binding(env, name, span) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let bid = self.alloc_binding_id()
  let unwrapped = strip_parens(expr)
  match (var_kind, unwrapped.kind) {
    (Let, Func(pos_params, named_params, return_ty, body)) => {
      // Check for duplicate parameter names inside the function declaration.
      let seen : Map[String, Bool] = Map([])
      for p in pos_params {
        if seen.contains(p.name) {
          return Err(
            SemanticError::new(
              InvalidArgument,
              "duplicate parameter `\{p.name}` in function `\{name}`",
              p.span,
            ),
          )
        }
        seen.set(p.name, true)
      }
      for p in named_params {
        if seen.contains(p.name) {
          return Err(
            SemanticError::new(
              InvalidArgument,
              "duplicate parameter `\{p.name}` in function `\{name}`",
              p.span,
            ),
          )
        }
        seen.set(p.name, true)
      }
      env.bindings.set(
        name,
        Func(bid, name, pos_params, named_params, return_ty, body, env),
      )
    }
    _ => env.bindings.set(name, Var(bid, name, expr, var_kind, env, span))
  }
  Ok(())
}

///|

///|
fn Resolver::register_type_def(
  self : Resolver,
  env : Env,
  name : String,
  ty_expr : @syntax.TypeExpr,
  span : @syntax.Span,
) -> Result[Unit, SemanticError] {
  match check_new_binding(env, name, span) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let bid = self.alloc_binding_id()
  env.bindings.set(name, TypeDef(bid, name, ty_expr, env, span))
  self.registered_type_defs.push((bid, name, ty_expr, env, span))
  Ok(())
}

///|
fn Resolver::register_import(
  self : Resolver,
  env : Env,
  alias_opt : String?,
  path : Array[String],
  span : @syntax.Span,
) -> Result[Unit, SemanticError] {
  if path.is_empty() {
    return Err(
      SemanticError::new(InvalidArgument, "import path cannot be empty", span),
    )
  }
  if path.contains("*") {
    return Err(
      SemanticError::new(
        InvalidArgument,
        "wildcard import `\{join_parts(path)}` is not supported",
        span,
        hint="import specific items explicitly, e.g. `import mod.item`",
      ),
    )
  }
  let local_name = match alias_opt {
    Some(a) => a
    None => path[path.length() - 1]
  }
  match check_new_binding(env, local_name, span) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let bid = self.alloc_binding_id()
  env.bindings.set(local_name, Import(bid, path, env, span))
  Ok(())
}

///|
fn Resolver::register_module(
  self : Resolver,
  parent_env : Env,
  mod_name : String,
  stmts : Array[@syntax.Stmt],
  span : @syntax.Span,
) -> Result[Unit, SemanticError] {
  match check_new_binding(parent_env, mod_name, span) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let mod_env = Env::new(Some(parent_env))
  parent_env.modules.set(mod_name, mod_env)
  for stmt in stmts {
    match stmt.kind {
      VarDef(name, expr, var_kind) =>
        match self.register_var_def(mod_env, name, expr, var_kind, stmt.span) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
      ModuleDef(sub_name, sub_stmts) =>
        match self.register_module(mod_env, sub_name, sub_stmts, stmt.span) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
      TypeDef(type_name, ty_expr) =>
        match self.register_type_def(mod_env, type_name, ty_expr, stmt.span) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
      Import(alias_opt, path) =>
        match self.register_import(mod_env, alias_opt, path, stmt.span) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
      PrqlHeader(_) =>
        return Err(
          SemanticError::new(
            InvalidHeader,
            "`prql` header directive is only allowed at top level",
            stmt.span,
          ),
        )
      Query(expr) =>
        match self.register_var_def(mod_env, "main", expr, Into, stmt.span) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
    }
  }
  Ok(())
}

///|
/// Resolve a full relation expression (top-level query, `let`/`into` table, subquery)
/// into an `@rq.Relation`. Every `RelationKind::Pipeline` ends with a `Transform::Select`
/// whose `cids` match `Relation.columns` 1-to-1.
fn Resolver::resolve_relation_expr(
  self : Resolver,
  expr : @syntax.Expr,
  ctx : EvalCtx,
) -> Result[@rq.Relation, SemanticError] {
  let state = match self.resolve_pipeline_state(expr, ctx, None) {
    Ok(s) => s
    Err(e) => return Err(e)
  }
  let select_cids = state.frame.to_select_cids()
  let rel_cols = state.frame.to_relation_columns()
  state.transforms.push(Select(select_cids))
  Ok({ kind: Pipeline(state.transforms), columns: rel_cols, span: expr.span, })
}

///|
/// Resolve a pipeline expression starting either fresh (`initial: None`) or continuing
/// an active pipeline (`initial: Some(state)`).
fn Resolver::resolve_pipeline_state(
  self : Resolver,
  expr : @syntax.Expr,
  ctx : EvalCtx,
  initial : PipelineState?,
) -> Result[PipelineState, SemanticError] {
  let unwrapped = strip_parens(expr)
  let stages : Array[@syntax.Expr] = match unwrapped.kind {
    Pipeline(st) => st
    _ => [unwrapped]
  }
  if stages.is_empty() {
    return Err(
      SemanticError::new(InvalidTransform, "empty pipeline", expr.span),
    )
  }
  let (init_state, start_idx) : (PipelineState, Int32) = match initial {
    Some(existing) => (existing, 0)
    None =>
      if stages.length() >= 2 {
        match self.match_piped_from_text_stage(stages[0], stages[1], ctx) {
          Ok(Some((named_args, ft_span))) =>
            match
              self.resolve_from_text_pipeline(
                [stages[0]],
                named_args,
                ctx,
                ft_span,
              ) {
              Ok(s) => (s, 2)
              Err(e) => return Err(e)
            }
          Ok(None) =>
            match self.match_piped_read_file_stage(stages[0], stages[1], ctx) {
              Ok(Some((tr_name, named_args, rf_span))) =>
                match
                  self.resolve_read_file_pipeline(
                    tr_name,
                    [stages[0]],
                    named_args,
                    ctx,
                    rf_span,
                  ) {
                  Ok(s) => (s, 2)
                  Err(e) => return Err(e)
                }
              Ok(None) =>
                match self.resolve_pipeline_start(stages[0], ctx) {
                  Ok(s) => (s, 1)
                  Err(e) => return Err(e)
                }
              Err(e) => return Err(e)
            }
          Err(e) => return Err(e)
        }
      } else {
        match self.resolve_pipeline_start(stages[0], ctx) {
          Ok(s) => (s, 1)
          Err(e) => return Err(e)
        }
      }
  }
  let mut state = init_state
  for i in start_idx..<stages.length() {
    state = match self.apply_pipeline_stage(state, stages[i], ctx) {
      Ok(s) => s
      Err(e) => return Err(e)
    }
  }
  Ok(state)
}

///|
/// Resolve the first stage of a fresh relational pipeline (`from ...`, `let` table,
/// relation-producing custom function, or `CurrentRelation` parameter).
fn Resolver::resolve_pipeline_start(
  self : Resolver,
  stage : @syntax.Expr,
  ctx : EvalCtx,
) -> Result[PipelineState, SemanticError] {
  let unwrapped = strip_parens(stage)
  match unwrapped.kind {
    Pipeline(_) => self.resolve_pipeline_state(unwrapped, ctx, None)
    FuncCall(callee, args, named_args) => {
      let callee_u = strip_parens(callee)
      match callee_u.kind {
        Ident(parts) => {
          // User function, partial application, or imported std transform in scope takes precedence.
          let resolved_transform : String? = match
            self.resolve_env_lookup(ctx.env, parts, callee_u.span) {
            Ok(Some(User(Func(bid, fname, pos_p, named_p, ret_ty, body, fenv)))) =>
              return self.call_user_func_relation(
                bid,
                fname,
                pos_p,
                named_p,
                ret_ty,
                body,
                fenv,
                fenv,
                args,
                named_args,
                None,
                ctx,
                unwrapped.span,
              )
            Ok(Some(User(Var(_, _, _, Let, _, _))))
            | Ok(Some(User(Param(_)))) =>
              match self.resolve_callable(callee_u, ctx, NoShadow) {
                Ok(
                  Some(
                    UserClosure(
                      bid,
                      fname,
                      decl_env,
                      bound_env,
                      pos_p,
                      named_p,
                      ret_ty,
                      body,
                    ),
                  ),
                ) =>
                  return self.call_user_func_relation(
                    bid,
                    fname,
                    pos_p,
                    named_p,
                    ret_ty,
                    body,
                    decl_env,
                    bound_env,
                    args,
                    named_args,
                    None,
                    ctx,
                    unwrapped.span,
                  )
                Ok(Some(StdTransformPartial(tr, bound_pos, bound_named))) =>
                  return self.start_std_transform_partial(
                    tr,
                    bound_pos,
                    bound_named,
                    args,
                    named_args,
                    ctx,
                    unwrapped.span,
                  )
                Ok(_) => None
                Err(e) => return Err(e)
              }
            Ok(Some(User(TypeDef(_, _, _, _, _)))) | Ok(Some(StdType(_))) =>
              return Err(
                SemanticError::new(
                  InvalidArgument,
                  "type `\{join_parts(parts)}` cannot be called as a relation producer",
                  callee_u.span,
                ),
              )
            Ok(Some(StdTransform(tr))) => Some(tr)
            Ok(Some(_)) => None
            Ok(None) => lookup_transform_name(parts)
            Err(e) => return Err(e)
          }
          match resolved_transform {
            Some("from") => {
              if !named_args.is_empty() {
                return Err(
                  SemanticError::new(
                    UnknownNamedArg,
                    "`from` does not accept named argument `\{named_args[0].name}`",
                    named_args[0].span,
                  ),
                )
              }
              if args.length() != 1 {
                return Err(
                  SemanticError::new(
                    InvalidArity,
                    "`from` expects 1 argument, got \{args.length()}",
                    unwrapped.span,
                  ),
                )
              }
              let (tref, frame) = match
                self.resolve_relation_arg(args[0], ctx, false) {
                Ok(pair) => pair
                Err(e) => return Err(e)
              }
              return Ok({
                transforms: [From(tref)],
                frame,
                in_window: false,
                sort_mutated_in_window: false,
                sql_sort: [],
                window_entry_sql_sort: [],
                reset_window_sort_anchor: false,
              })
            }
            Some("from_text") =>
              return self.resolve_from_text_pipeline(
                args,
                named_args,
                ctx,
                unwrapped.span,
              )
            Some("read_csv" | "read_parquet" | "read_json" as tr_name) =>
              return self.resolve_read_file_pipeline(
                tr_name,
                args,
                named_args,
                ctx,
                unwrapped.span,
              )
            Some(other) =>
              return Err(
                SemanticError::new(
                  InvalidTransform,
                  "transform `\{other}` cannot start a query pipeline; start with `from <table>`",
                  unwrapped.span,
                ),
              )
            None =>
              return Err(
                SemanticError::new(
                  InvalidTransform,
                  "unknown relation producer `\{join_parts(parts)}` at start of pipeline",
                  callee_u.span,
                ),
              )
          }
        }
        Func(pos_p, named_p, ret_ty, body) =>
          self.call_user_func_relation(
            -1,
            "<lambda>",
            pos_p,
            named_p,
            ret_ty,
            body,
            ctx.env,
            ctx.env,
            args,
            named_args,
            None,
            ctx,
            unwrapped.span,
          )
        FuncCall(_, _, _) =>
          match self.resolve_callable(callee_u, ctx, NoShadow) {
            Ok(
              Some(
                UserClosure(
                  bid,
                  fname,
                  decl_env,
                  bound_env,
                  pos_p,
                  named_p,
                  ret_ty,
                  body,
                ),
              ),
            ) =>
              self.call_user_func_relation(
                bid,
                fname,
                pos_p,
                named_p,
                ret_ty,
                body,
                decl_env,
                bound_env,
                args,
                named_args,
                None,
                ctx,
                unwrapped.span,
              )
            Ok(Some(StdTransformPartial(tr, bound_pos, bound_named))) =>
              self.start_std_transform_partial(
                tr,
                bound_pos,
                bound_named,
                args,
                named_args,
                ctx,
                unwrapped.span,
              )
            Ok(_) =>
              Err(
                SemanticError::new(
                  InvalidTransform,
                  "pipeline must start with `from` or a relation",
                  unwrapped.span,
                ),
              )
            Err(e) => Err(e)
          }
        _ =>
          Err(
            SemanticError::new(
              InvalidTransform,
              "pipeline must start with `from` or a relation",
              unwrapped.span,
            ),
          )
      }
    }
    Ident(parts) =>
      match self.resolve_env_lookup(ctx.env, parts, unwrapped.span) {
        Ok(Some(User(CurrentRelation))) =>
          Err(
            SemanticError::new(
              InvalidTransform,
              "internal relation binding used without active pipeline",
              unwrapped.span,
            ),
          )
        Ok(Some(User(Var(bid, "main", _, _, _, _)))) if ctx.active_vars.contains(
            bid,
          ) =>
          Err(
            SemanticError::new(
              RecursionDetected,
              "cyclic relation reference to `main`",
              unwrapped.span,
            ),
          )
        Ok(Some(User(Var(_, _, _, _, _, _)))) => {
          let (tref, frame) = match
            self.resolve_relation_arg(unwrapped, ctx, false) {
            Ok(pair) => pair
            Err(e) => return Err(e)
          }
          Ok({
            transforms: [From(tref)],
            frame,
            in_window: false,
            sort_mutated_in_window: false,
            sql_sort: [],
            window_entry_sql_sort: [],
            reset_window_sort_anchor: false,
          })
        }
        Ok(Some(User(Param(bound)))) => {
          let bound_ctx : EvalCtx = {
            env: bound.env,
            active_calls: bound.active_calls,
            active_vars: bound.active_vars,
          }
          self.resolve_pipeline_state(bound.expr, bound_ctx, None)
        }
        Ok(Some(User(Func(bid, fname, pos_p, named_p, ret_ty, body, fenv)))) =>
          self.call_user_func_relation(
            bid,
            fname,
            pos_p,
            named_p,
            ret_ty,
            body,
            fenv,
            fenv,
            [],
            [],
            None,
            ctx,
            unwrapped.span,
          )
        Ok(Some(User(TypeDef(_, _, _, _, _)))) | Ok(Some(StdType(_))) =>
          Err(
            SemanticError::new(
              InvalidArgument,
              "type `\{join_parts(parts)}` cannot be used as a relation",
              unwrapped.span,
            ),
          )
        Err(e) => Err(e)
        _ =>
          Err(
            SemanticError::new(
              InvalidTransform,
              "pipeline must start with `from`, found `\{join_parts(parts)}`",
              unwrapped.span,
              hint="write `from \{join_parts(parts)}` to query an external table",
            ),
          )
      }
    Array(rows) if !rows.is_empty() && strip_parens(rows[0]).kind is Tuple(_) => {
      let (tref, frame) = match
        self.resolve_relation_arg(unwrapped, ctx, false) {
        Ok(pair) => pair
        Err(e) => return Err(e)
      }
      Ok({
        transforms: [From(tref)],
        frame,
        in_window: false,
        sort_mutated_in_window: false,
        sql_sort: [],
        window_entry_sql_sort: [],
        reset_window_sort_anchor: false,
      })
    }
    _ =>
      Err(
        SemanticError::new(
          InvalidTransform,
          "pipeline must start with `from` or a relation expression",
          unwrapped.span,
        ),
      )
  }
}

///|
/// Apply a single subsequent stage to an active `PipelineState`.
fn Resolver::apply_pipeline_stage(
  self : Resolver,
  state : PipelineState,
  stage : @syntax.Expr,
  ctx : EvalCtx,
) -> Result[PipelineState, SemanticError] {
  let unwrapped = strip_parens(stage)
  match unwrapped.kind {
    Pipeline(sub_stages) => {
      let mut cur = state
      for s in sub_stages {
        cur = match self.apply_pipeline_stage(cur, s, ctx) {
          Ok(next) => next
          Err(e) => return Err(e)
        }
      }
      Ok(cur)
    }
    Ident(parts) =>
      match self.resolve_env_lookup(ctx.env, parts, unwrapped.span) {
        Ok(Some(User(Func(bid, fname, pos_p, named_p, ret_ty, body, fenv)))) =>
          self.call_user_func_relation(
            bid,
            fname,
            pos_p,
            named_p,
            ret_ty,
            body,
            fenv,
            fenv,
            [],
            [],
            Some(state),
            ctx,
            unwrapped.span,
          )
        Ok(Some(User(Var(bid, vname, vexpr, Let, venv, _)))) => {
          if ctx.active_vars.contains(bid) {
            return Err(
              SemanticError::new(
                RecursionDetected,
                "cyclic variable expansion detected for `\{vname}`",
                unwrapped.span,
              ),
            )
          }
          match self.step(unwrapped.span) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
          let next_vars = ctx.active_vars.copy()
          next_vars.push(bid)
          let sub_ctx : EvalCtx = {
            env: venv,
            active_calls: ctx.active_calls,
            active_vars: next_vars,
          }
          self.apply_pipeline_stage(state, vexpr, sub_ctx)
        }
        Ok(Some(User(Param(bound)))) => {
          match self.step(unwrapped.span) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
          let bound_ctx : EvalCtx = {
            env: bound.env,
            active_calls: bound.active_calls,
            active_vars: bound.active_vars,
          }
          self.apply_pipeline_stage(state, bound.expr, bound_ctx)
        }
        Ok(Some(User(TypeDef(_, _, _, _, _)))) | Ok(Some(StdType(_))) =>
          Err(
            SemanticError::new(
              InvalidArgument,
              "type `\{join_parts(parts)}` cannot be used as a pipeline transform",
              unwrapped.span,
            ),
          )
        Ok(
          Some(
            StdTransform(
              "from"
              | "from_text"
              | "read_csv"
              | "read_parquet"
              | "read_json",
            ),
          ),
        ) =>
          Err(
            SemanticError::new(
              InvalidTransform,
              "`\{join_parts(parts)}` is only allowed at the beginning of a pipeline",
              unwrapped.span,
            ),
          )
        Err(e) => Err(e)
        _ =>
          match lookup_transform_name(parts) {
            Some(
              "from"
              | "from_text"
              | "read_csv"
              | "read_parquet"
              | "read_json",
            ) =>
              Err(
                SemanticError::new(
                  InvalidTransform,
                  "`\{join_parts(parts)}` is only allowed at the beginning of a pipeline",
                  unwrapped.span,
                ),
              )
            _ =>
              Err(
                SemanticError::new(
                  InvalidTransform,
                  "unknown pipeline transform `\{join_parts(parts)}`",
                  unwrapped.span,
                ),
              )
          }
      }
    FuncCall(callee, args, named_args) => {
      let callee_u = strip_parens(callee)
      match callee_u.kind {
        Ident(parts) => {
          // Check user-defined function, partially-applied callable, or imported std transform first.
          let resolved_transform : String? = match
            self.resolve_env_lookup(ctx.env, parts, callee_u.span) {
            Ok(Some(User(Func(bid, fname, pos_p, named_p, ret_ty, body, fenv)))) =>
              return self.call_user_func_relation(
                bid,
                fname,
                pos_p,
                named_p,
                ret_ty,
                body,
                fenv,
                fenv,
                args,
                named_args,
                Some(state),
                ctx,
                unwrapped.span,
              )
            Ok(Some(User(Var(_, _, _, Let, _, _))))
            | Ok(Some(User(Param(_)))) =>
              match
                self.resolve_callable(callee_u, ctx, SingleFrame(state.frame)) {
                Ok(
                  Some(
                    UserClosure(
                      bid,
                      fname,
                      decl_env,
                      bound_env,
                      pos_p,
                      named_p,
                      ret_ty,
                      body,
                    ),
                  ),
                ) =>
                  return self.call_user_func_relation(
                    bid,
                    fname,
                    pos_p,
                    named_p,
                    ret_ty,
                    body,
                    decl_env,
                    bound_env,
                    args,
                    named_args,
                    Some(state),
                    ctx,
                    unwrapped.span,
                  )
                Ok(Some(StdTransformPartial(tr, bound_pos, bound_named))) =>
                  return self.apply_std_transform_partial(
                    state,
                    tr,
                    bound_pos,
                    bound_named,
                    args,
                    named_args,
                    ctx,
                    unwrapped.span,
                  )
                Ok(_) => None
                Err(e) => return Err(e)
              }
            Ok(Some(User(TypeDef(_, _, _, _, _)))) | Ok(Some(StdType(_))) =>
              return Err(
                SemanticError::new(
                  InvalidArgument,
                  "type `\{join_parts(parts)}` cannot be called as a pipeline transform",
                  callee_u.span,
                ),
              )
            Ok(Some(StdTransform(tr))) => Some(tr)
            Ok(Some(_)) => None
            Ok(None) => lookup_transform_name(parts)
            Err(e) => return Err(e)
          }
          match resolved_transform {
            Some(tr) =>
              self.apply_std_transform(
                state,
                tr,
                args,
                named_args,
                ctx,
                unwrapped.span,
              )
            None =>
              Err(
                SemanticError::new(
                  InvalidTransform,
                  "unknown pipeline transform `\{join_parts(parts)}`",
                  callee_u.span,
                ),
              )
          }
        }
        Func(pos_p, named_p, ret_ty, body) =>
          self.call_user_func_relation(
            -1,
            "<lambda>",
            pos_p,
            named_p,
            ret_ty,
            body,
            ctx.env,
            ctx.env,
            args,
            named_args,
            Some(state),
            ctx,
            unwrapped.span,
          )
        FuncCall(_, _, _) =>
          match self.resolve_callable(callee_u, ctx, SingleFrame(state.frame)) {
            Ok(
              Some(
                UserClosure(
                  bid,
                  fname,
                  decl_env,
                  bound_env,
                  pos_p,
                  named_p,
                  ret_ty,
                  body,
                ),
              ),
            ) =>
              self.call_user_func_relation(
                bid,
                fname,
                pos_p,
                named_p,
                ret_ty,
                body,
                decl_env,
                bound_env,
                args,
                named_args,
                Some(state),
                ctx,
                unwrapped.span,
              )
            Ok(Some(StdTransformPartial(tr, bound_pos, bound_named))) =>
              self.apply_std_transform_partial(
                state,
                tr,
                bound_pos,
                bound_named,
                args,
                named_args,
                ctx,
                unwrapped.span,
              )
            Ok(_) =>
              Err(
                SemanticError::new(
                  InvalidTransform,
                  "invalid pipeline stage; expected a transform or function",
                  unwrapped.span,
                ),
              )
            Err(e) => Err(e)
          }
        _ =>
          Err(
            SemanticError::new(
              InvalidTransform,
              "invalid pipeline stage; expected a transform or function",
              unwrapped.span,
            ),
          )
      }
    }
    _ =>
      Err(
        SemanticError::new(
          InvalidTransform,
          "invalid pipeline stage; expected a transform or function",
          unwrapped.span,
        ),
      )
  }
}

///|
/// Dispatch a built-in relational transform stage onto an active `PipelineState`.
fn Resolver::apply_std_transform(
  self : Resolver,
  state : PipelineState,
  tr : String,
  args : Array[@syntax.Expr],
  named_args : Array[@syntax.NamedArg],
  ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[PipelineState, SemanticError] {
  match tr {
    "from" =>
      Err(
        SemanticError::new(
          InvalidTransform,
          "`from` is only allowed at the beginning of a pipeline",
          span,
        ),
      )
    "from_text" | "read_csv" | "read_parquet" | "read_json" =>
      Err(
        SemanticError::new(
          InvalidTransform,
          "`\{tr}` is only allowed at the beginning of a pipeline",
          span,
        ),
      )
    "filter" => self.apply_filter(state, args, named_args, ctx, span)
    "derive" => self.apply_derive(state, args, named_args, ctx, span)
    "select" => self.apply_select(state, args, named_args, ctx, span)
    "sort" => self.apply_sort(state, args, named_args, ctx, span)
    "take" => self.apply_take(state, args, named_args, ctx, span)
    "group" => self.apply_group(state, args, named_args, ctx, span)
    "aggregate" => self.apply_aggregate(state, args, named_args, ctx, span)
    "window" => self.apply_window(state, args, named_args, ctx, span)
    "join" => self.apply_join(state, args, named_args, ctx, span)
    "append" => self.apply_set_op(state, Append, args, named_args, ctx, span)
    "remove" => self.apply_set_op(state, Remove, args, named_args, ctx, span)
    "intersect" =>
      self.apply_set_op(state, Intersect, args, named_args, ctx, span)
    "loop" => self.apply_loop(state, args, named_args, ctx, span)
    _ =>
      Err(
        SemanticError::new(
          InvalidTransform,
          "unknown pipeline transform `\{tr}`",
          span,
        ),
      )
  }
}

///|
/// Package lazily bound positional and named arguments of a partially-applied built-in
/// transform into a fresh child `EvalCtx` using collision-free synthetic `Param` keys
/// so every transform preserves each argument's original lexical environment while
/// deferring relation-frame column resolution until application time.
fn merge_partial_transform_args(
  bound_pos : Array[BoundExpr],
  bound_named : Array[BoundNamedArg],
  caller_args : Array[@syntax.Expr],
  caller_named : Array[@syntax.NamedArg],
  caller_ctx : EvalCtx,
) -> (Array[@syntax.Expr], Array[@syntax.NamedArg], EvalCtx) {
  if bound_pos.is_empty() && bound_named.is_empty() {
    return (caller_args, caller_named, caller_ctx)
  }
  let merged_env = Env::new(Some(caller_ctx.env))
  let all_args : Array[@syntax.Expr] = []
  for i in 0..<bound_pos.length() {
    let key = "\u{0}parg_\{i}"
    merged_env.bindings.set(key, Param(bound_pos[i]))
    all_args.push({ kind: Ident([key]), span: bound_pos[i].expr.span, })
  }
  for a in caller_args {
    all_args.push(a)
  }
  let all_named : Array[@syntax.NamedArg] = []
  for i in 0..<bound_named.length() {
    let bna = bound_named[i]
    let key = "\u{0}narg_\{i}"
    merged_env.bindings.set(
      key,
      Param({
        expr: bna.expr,
        env: bna.ctx.env,
        active_calls: bna.ctx.active_calls,
        active_vars: bna.ctx.active_vars,
      }),
    )
    all_named.push({
      name: bna.name,
      value: { kind: Ident([key]), span: bna.expr.span, },
      span: bna.span,
    })
  }
  for na in caller_named {
    all_named.push(na)
  }
  let merged_ctx : EvalCtx = {
    env: merged_env,
    active_calls: caller_ctx.active_calls,
    active_vars: caller_ctx.active_vars,
  }
  (all_args, all_named, merged_ctx)
}

///|
fn Resolver::apply_std_transform_partial(
  self : Resolver,
  state : PipelineState,
  tr : String,
  bound_pos : Array[BoundExpr],
  bound_named : Array[BoundNamedArg],
  caller_args : Array[@syntax.Expr],
  caller_named : Array[@syntax.NamedArg],
  caller_ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[PipelineState, SemanticError] {
  let (all_args, all_named, merged_ctx) = merge_partial_transform_args(
    bound_pos, bound_named, caller_args, caller_named, caller_ctx,
  )
  self.apply_std_transform(state, tr, all_args, all_named, merged_ctx, span)
}

///|
fn Resolver::start_std_transform_partial(
  self : Resolver,
  tr : String,
  bound_pos : Array[BoundExpr],
  bound_named : Array[BoundNamedArg],
  caller_args : Array[@syntax.Expr],
  caller_named : Array[@syntax.NamedArg],
  caller_ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[PipelineState, SemanticError] {
  let (all_args, all_named, merged_ctx) = merge_partial_transform_args(
    bound_pos, bound_named, caller_args, caller_named, caller_ctx,
  )
  match tr {
    "from" => {
      if !all_named.is_empty() {
        return Err(
          SemanticError::new(
            UnknownNamedArg,
            "`from` does not accept named argument `\{all_named[0].name}`",
            all_named[0].span,
          ),
        )
      }
      if all_args.length() != 1 {
        return Err(
          SemanticError::new(
            InvalidArity,
            "`from` expects 1 argument, got \{all_args.length()}",
            span,
          ),
        )
      }
      let (tref, frame) = match
        self.resolve_relation_arg(all_args[0], merged_ctx, false) {
        Ok(pair) => pair
        Err(e) => return Err(e)
      }
      Ok({
        transforms: [From(tref)],
        frame,
        in_window: false,
        sort_mutated_in_window: false,
        sql_sort: [],
        window_entry_sql_sort: [],
        reset_window_sort_anchor: false,
      })
    }
    "from_text" =>
      self.resolve_from_text_pipeline(all_args, all_named, merged_ctx, span)
    "read_csv" | "read_parquet" | "read_json" =>
      self.resolve_read_file_pipeline(tr, all_args, all_named, merged_ctx, span)
    other =>
      Err(
        SemanticError::new(
          InvalidTransform,
          "transform `\{other}` cannot start a query pipeline; start with `from <table>`",
          span,
        ),
      )
  }
}

///|
/// Invoke a user-defined function in relational pipeline position.
/// If `piped_state` is `Some(state)`, it is bound to the final positional parameter
/// as `CurrentRelation`.
fn Resolver::call_user_func_relation(
  self : Resolver,
  bid : Int32,
  fname : String,
  pos_params : Array[@syntax.FuncParam],
  named_params : Array[@syntax.FuncParam],
  return_ty : String?,
  body : @syntax.Expr,
  decl_env : Env,
  bound_env : Env,
  raw_args : Array[@syntax.Expr],
  raw_named : Array[@syntax.NamedArg],
  piped_state : PipelineState?,
  caller_ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[PipelineState, SemanticError] {
  match self.step(span) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  if bid >= 0 && caller_ctx.active_calls.contains(bid) {
    return Err(
      SemanticError::new(
        RecursionDetected,
        "recursive call detected for function `\{fname}`",
        span,
      ),
    )
  }
  match self.enter_call(span) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let res = self.call_user_func_relation_body(
    bid, fname, pos_params, named_params, return_ty, body, decl_env, bound_env, raw_args,
    raw_named, piped_state, caller_ctx, span,
  )
  self.leave_call()
  res
}

///|
/// Built-in and structured PRQL 0.13 parameter type annotations supported by
/// `validate_func_param_types` and `type` declarations.
/// `ExpAlias(bid, name, target)` preserves alias identity for O(N) diamond-DAG
/// compatibility memoization and readable, bounded diagnostic formatting.
priv enum ExpectedParamType {
  ExpInt
  ExpFloat
  ExpText
  ExpBool
  ExpDate
  ExpTime
  ExpTimestamp
  ExpArray(ExpectedParamType?)
  ExpRange
  ExpFunc(Array[ExpectedParamType]?, ExpectedParamType?)
  ExpRelation
  ExpTuple(Array[(String?, ExpectedParamType)]?, Bool)
  ExpAlias(Int32, String, ExpectedParamType)
}

///|
fn unwrap_expected_alias(ty : ExpectedParamType) -> ExpectedParamType {
  let mut cur = ty
  while true {
    match cur {
      ExpAlias(_, _, inner) => cur = inner
      _ => return cur
    }
  }
  cur
}

///|
fn utf8_byte_len(s : String) -> Int32 {
  let mut total : Int32 = 0
  for ch in s {
    let code = ch.to_int()
    if code <= 0x7F {
      total += 1
    } else if code <= 0x7FF {
      total += 2
    } else if code <= 0xFFFF {
      total += 3
    } else {
      total += 4
    }
  }
  total
}

///|
priv struct BoundedTypeFmt {
  parts : Array[(String, Int32)]
  mut written_bytes : Int32
  max_bytes : Int32
  mut truncated : Bool
}

///|
fn BoundedTypeFmt::write(self : BoundedTypeFmt, s : String) -> Unit {
  if self.truncated {
    return
  }
  let n = utf8_byte_len(s)
  if self.written_bytes + n <= self.max_bytes {
    self.parts.push((s, n))
    self.written_bytes += n
    return
  }
  // Truncate cleanly on a chunk boundary and strictly reserve 3 UTF-8 bytes for "...".
  while !self.parts.is_empty() && self.written_bytes + 3 > self.max_bytes {
    match self.parts.pop() {
      Some((_, prev_n)) => self.written_bytes -= prev_n
      None => break
    }
  }
  if self.written_bytes + 3 <= self.max_bytes {
    self.parts.push(("...", 3))
    self.written_bytes += 3
  }
  self.truncated = true
}

///|
fn BoundedTypeFmt::to_string(self : BoundedTypeFmt) -> String {
  let sb = StringBuilder()
  for part in self.parts {
    sb.write_string(part.0)
  }
  sb.to_string()
}

///|
fn write_expected_type_bounded(
  ty : ExpectedParamType,
  depth : Int32,
  max_depth : Int32,
  fmt : BoundedTypeFmt,
) -> Unit {
  if fmt.truncated {
    return
  }
  if depth > 0 {
    match ty {
      ExpAlias(_, name, _) => {
        fmt.write(name)
        return
      }
      _ => ()
    }
  }
  let inner = unwrap_expected_alias(ty)
  if depth >= max_depth {
    match inner {
      ExpInt => fmt.write("int")
      ExpFloat => fmt.write("float")
      ExpText => fmt.write("text")
      ExpBool => fmt.write("bool")
      ExpDate => fmt.write("date")
      ExpTime => fmt.write("time")
      ExpTimestamp => fmt.write("timestamp")
      ExpArray(None) => fmt.write("array")
      ExpRange => fmt.write("range")
      ExpFunc(None, None) => fmt.write("func")
      ExpRelation => fmt.write("relation")
      ExpTuple(None, _) => fmt.write("tuple")
      _ => fmt.write("...")
    }
    return
  }
  match inner {
    ExpInt => fmt.write("int")
    ExpFloat => fmt.write("float")
    ExpText => fmt.write("text")
    ExpBool => fmt.write("bool")
    ExpDate => fmt.write("date")
    ExpTime => fmt.write("time")
    ExpTimestamp => fmt.write("timestamp")
    ExpArray(None) => fmt.write("array")
    ExpArray(Some(elem)) => {
      fmt.write("[")
      write_expected_type_bounded(elem, depth + 1, max_depth, fmt)
      if !fmt.truncated {
        fmt.write("]")
      }
    }
    ExpRange => fmt.write("range")
    ExpFunc(None, None) => fmt.write("func")
    ExpFunc(params_opt, ret_opt) => {
      fmt.write("func")
      match params_opt {
        Some(params) =>
          for p in params {
            if fmt.truncated {
              break
            }
            fmt.write(" ")
            write_expected_type_bounded(p, depth + 1, max_depth, fmt)
          }
        None => ()
      }
      match ret_opt {
        Some(ret) if !fmt.truncated => {
          fmt.write(" -> ")
          write_expected_type_bounded(ret, depth + 1, max_depth, fmt)
        }
        _ => ()
      }
    }
    ExpRelation => fmt.write("relation")
    ExpTuple(None, _) => fmt.write("tuple")
    ExpTuple(Some(fields), has_wc) => {
      if fields.is_empty() && !has_wc {
        fmt.write("{}")
        return
      }
      fmt.write("{")
      for i in 0..<fields.length() {
        if fmt.truncated {
          break
        }
        if i > 0 {
          fmt.write(", ")
        }
        let (fname, fty) = fields[i]
        match fname {
          Some(n) => {
            fmt.write(n)
            fmt.write(" = ")
            write_expected_type_bounded(fty, depth + 1, max_depth, fmt)
          }
          None => write_expected_type_bounded(fty, depth + 1, max_depth, fmt)
        }
      }
      if has_wc && !fmt.truncated {
        if !fields.is_empty() {
          fmt.write(", ")
        }
        fmt.write("..")
      }
      if !fmt.truncated {
        fmt.write("}")
      }
    }
    ExpAlias(_, name, _) => fmt.write(name)
  }
}

///|
/// Format an `ExpectedParamType` with strict depth (6) and UTF-8 byte (256) budgets,
/// preferring nested alias names so even deep diamond type DAGs render in O(1) time/space.
fn ExpectedParamType::as_str(self : ExpectedParamType) -> String {
  let fmt : BoundedTypeFmt = {
    parts: [],
    written_bytes: 0,
    max_bytes: 256,
    truncated: false,
  }
  write_expected_type_bounded(self, 0, 6, fmt)
  fmt.to_string()
}

///|
/// Static signature information captured for function values (`let` functions,
/// lambdas, `std.as`, `std.*` transforms, and `std.*` builtins) during higher-order
/// `func` type validation.
priv struct StaticFuncSig {
  min_pos_params : Int32
  max_pos_params : Int32?
  param_types : Array[ExpectedParamType?]?
  return_type : ExpectedParamType?
}

///|
/// Statically inferred expression type produced by the pure read-only AST/Env analyzer.
priv enum StaticExprType {
  TyInt
  TyFloat
  TyText
  TyBool
  TyDate
  TyTime
  TyTimestamp
  TyNull
  TyArray
  TyInlineTable
  TyRelation
  TyRange
  TyFunc(StaticFuncSig?)
  TyTuple
  TyUnknown
}

///|
fn static_expr_types_equal_for_case(
  a : StaticExprType,
  b : StaticExprType,
) -> Bool {
  match (a, b) {
    (TyInt, TyInt)
    | (TyFloat, TyFloat)
    | (TyText, TyText)
    | (TyBool, TyBool)
    | (TyDate, TyDate)
    | (TyTime, TyTime)
    | (TyTimestamp, TyTimestamp)
    | (TyNull, TyNull)
    | (TyArray, TyArray)
    | (TyInlineTable, TyInlineTable)
    | (TyRelation, TyRelation)
    | (TyRange, TyRange)
    | (TyTuple, TyTuple)
    | (TyUnknown, TyUnknown) => true
    _ => false
  }
}

///|
fn StaticFuncSig::as_str(self : StaticFuncSig) -> String {
  let fmt : BoundedTypeFmt = {
    parts: [],
    written_bytes: 0,
    max_bytes: 256,
    truncated: false,
  }
  fmt.write("func")
  match self.param_types {
    Some(params) =>
      for p in params {
        if fmt.truncated {
          break
        }
        fmt.write(" ")
        match p {
          Some(ty) => write_expected_type_bounded(ty, 1, 6, fmt)
          None => fmt.write("?")
        }
      }
    None => ()
  }
  match self.return_type {
    Some(ret) if !fmt.truncated => {
      fmt.write(" -> ")
      write_expected_type_bounded(ret, 1, 6, fmt)
    }
    _ => ()
  }
  fmt.to_string()
}

///|
fn StaticExprType::as_str(self : StaticExprType) -> String {
  match self {
    TyInt => "int"
    TyFloat => "float"
    TyText => "text"
    TyBool => "bool"
    TyDate => "date"
    TyTime => "time"
    TyTimestamp => "timestamp"
    TyNull => "null"
    TyArray => "array"
    TyInlineTable => "relation"
    TyRelation => "relation"
    TyRange => "range"
    TyFunc(Some(sig)) => sig.as_str()
    TyFunc(None) => "func"
    TyTuple => "tuple"
    TyUnknown => "unknown"
  }
}

///|
/// Resolve a `@syntax.TypeExpr` in lexical `env`, expanding `type` aliases and
/// `import`ed types with cycle detection (`active_types`), iterative pure-alias
/// chain unwinding (O(1) stack depth for arbitrarily deep acyclic alias chains),
/// and recursion depth guarding for compound `Tuple`/`Array`/`Func` types.
fn Resolver::resolve_type_expr(
  self : Resolver,
  ty : @syntax.TypeExpr,
  env : Env,
  active_types : Array[Int32],
) -> Result[ExpectedParamType, SemanticError] {
  let mut cur_ty = ty
  let mut cur_env = env
  let chain : Array[(Int32, String)] = []
  let chain_bids : Map[Int32, Bool] = Map([])
  while true {
    match self.step(cur_ty.span) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
    match cur_ty.kind {
      Named(parts) => {
        if parts.is_empty() {
          return Err(
            SemanticError::new(UndefinedIdent, "empty type name", cur_ty.span),
          )
        }
        match self.resolve_env_lookup(cur_env, parts, cur_ty.span) {
          Err(e) => return Err(e)
          Ok(Some(User(TypeDef(bid, tname, rhs, def_env, def_span)))) => {
            let err_span = if cur_ty.span.len() > 0 {
              cur_ty.span
            } else {
              def_span
            }
            if active_types.contains(bid) || chain_bids.contains(bid) {
              return Err(
                SemanticError::new(
                  RecursionDetected,
                  "cyclic type definition detected for `\{tname}`",
                  err_span,
                ),
              )
            }
            match self.resolved_types.get(bid) {
              Some(cached) => {
                let mut acc = cached
                let mut k = chain.length() - 1
                while k >= 0 {
                  let (cbid, cname) = chain[k]
                  acc = ExpAlias(cbid, cname, acc)
                  self.resolved_types.set(cbid, acc)
                  k -= 1
                }
                return Ok(acc)
              }
              None => ()
            }
            chain.push((bid, tname))
            chain_bids.set(bid, true)
            cur_ty = rhs
            cur_env = def_env
            continue
          }
          Ok(Some(StdType(exp))) => {
            let mut acc = exp
            let mut k = chain.length() - 1
            while k >= 0 {
              let (cbid, cname) = chain[k]
              acc = ExpAlias(cbid, cname, acc)
              self.resolved_types.set(cbid, acc)
              k -= 1
            }
            return Ok(acc)
          }
          Ok(Some(User(Var(_, vname, _, _, _, _)))) =>
            return Err(
              SemanticError::new(
                InvalidArgument,
                "expected a type, but found value `\{vname}`",
                cur_ty.span,
              ),
            )
          Ok(Some(User(Func(_, fname, _, _, _, _, _)))) =>
            return Err(
              SemanticError::new(
                InvalidArgument,
                "expected a type, but found function `\{fname}`",
                cur_ty.span,
              ),
            )
          Ok(Some(User(Param(_)))) | Ok(Some(User(CurrentRelation))) =>
            return Err(
              SemanticError::new(
                InvalidArgument,
                "expected a type, but found value `\{join_parts(parts)}`",
                cur_ty.span,
              ),
            )
          Ok(Some(StdBuiltin(_)))
          | Ok(Some(StdTransform(_)))
          | Ok(Some(StdCast)) =>
            return Err(
              SemanticError::new(
                InvalidArgument,
                "expected a type, but found `\{join_parts(parts)}`",
                cur_ty.span,
              ),
            )
          Ok(Some(Module(_)))
          | Ok(Some(StdModule(_)))
          | Ok(Some(User(Import(_, _, _, _)))) =>
            return Err(
              SemanticError::new(
                InvalidArgument,
                "expected a type, but found `\{join_parts(parts)}`",
                cur_ty.span,
              ),
            )
          Ok(None) => ()
        }
        let builtin_name : String? = match parts {
          [name] => Some(name)
          ["std", name] => Some(name)
          _ => None
        }
        let base_exp = match builtin_name {
          Some(name) =>
            match parse_builtin_type_name(name) {
              Some(exp) => exp
              None =>
                return Err(
                  SemanticError::new(
                    UndefinedIdent,
                    "unknown type `\{join_parts(parts)}`",
                    cur_ty.span,
                  ),
                )
            }
          None =>
            return Err(
              SemanticError::new(
                UndefinedIdent,
                "unknown type `\{join_parts(parts)}`",
                cur_ty.span,
              ),
            )
        }
        let mut acc = base_exp
        let mut k = chain.length() - 1
        while k >= 0 {
          let (cbid, cname) = chain[k]
          acc = ExpAlias(cbid, cname, acc)
          self.resolved_types.set(cbid, acc)
          k -= 1
        }
        return Ok(acc)
      }
      _ => break
    }
  }
  let next_active = if chain.is_empty() {
    active_types
  } else {
    let copied = active_types.copy()
    for pair in chain {
      let (cbid, _) = pair
      copied.push(cbid)
    }
    copied
  }
  match self.enter_eval_depth(cur_ty.span) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let compound_res : Result[ExpectedParamType, SemanticError] = match
    cur_ty.kind {
    Tuple(fields) => {
      let resolved : Array[(String?, ExpectedParamType)] = []
      let mut has_wc = false
      let mut field_err : SemanticError? = None
      for field in fields {
        match field {
          Single(name_opt, fty) =>
            match self.resolve_type_expr(fty, cur_env, next_active) {
              Ok(t) => resolved.push((name_opt, t))
              Err(e) => {
                field_err = Some(e)
                break
              }
            }
          Wildcard => has_wc = true
        }
      }
      match field_err {
        Some(e) => Err(e)
        None => Ok(ExpTuple(Some(resolved), has_wc))
      }
    }
    Array(None) => Ok(ExpArray(None))
    Array(Some(elem)) =>
      match self.resolve_type_expr(elem, cur_env, next_active) {
        Ok(exp) => Ok(ExpArray(Some(exp)))
        Err(e) => Err(e)
      }
    Func(params_opt, ret_opt) => {
      let mut sig_err : SemanticError? = None
      let resolved_params : Array[ExpectedParamType]? = match params_opt {
        Some(params) => {
          let out : Array[ExpectedParamType] = []
          for pty in params {
            match self.resolve_type_expr(pty, cur_env, next_active) {
              Ok(t) => out.push(t)
              Err(e) => {
                sig_err = Some(e)
                break
              }
            }
          }
          Some(out)
        }
        None => None
      }
      match sig_err {
        Some(e) => Err(e)
        None => {
          let resolved_ret : ExpectedParamType? = match ret_opt {
            Some(rty) =>
              match self.resolve_type_expr(rty, cur_env, next_active) {
                Ok(t) => Some(t)
                Err(e) => {
                  sig_err = Some(e)
                  None
                }
              }
            None => None
          }
          match sig_err {
            Some(e) => Err(e)
            None => Ok(ExpFunc(resolved_params, resolved_ret))
          }
        }
      }
    }
    Named(_) =>
      Err(
        SemanticError::new(
          InvalidArgument,
          "unexpected unresolved named type",
          cur_ty.span,
        ),
      )
  }
  self.leave_eval_depth()
  match compound_res {
    Ok(base) => {
      let mut acc = base
      let mut k = chain.length() - 1
      while k >= 0 {
        let (cbid, cname) = chain[k]
        acc = ExpAlias(cbid, cname, acc)
        self.resolved_types.set(cbid, acc)
        k -= 1
      }
      Ok(acc)
    }
    Err(e) => Err(e)
  }
}

///|
fn Resolver::resolve_type_annotation_str(
  self : Resolver,
  fname : String,
  target_label : String,
  ty_name : String,
  closure_env : Env,
  err_span : @syntax.Span,
) -> Result[ExpectedParamType, SemanticError] {
  let wrapper_src = "type __param_ty = " + ty_name
  let ty_expr = match
    @syntax.parse_with_limits(wrapper_src, self.limits.parse) {
    Ok(prog) =>
      if prog.stmts.length() == 1 {
        match prog.stmts[0].kind {
          TypeDef(_, te) => te
          _ =>
            return Err(
              SemanticError::new(
                InvalidArgument,
                "function `\{fname}`, \{target_label} has unknown type annotation `\{ty_name}`",
                err_span,
              ),
            )
        }
      } else {
        return Err(
          SemanticError::new(
            InvalidArgument,
            "function `\{fname}`, \{target_label} has unknown type annotation `\{ty_name}`",
            err_span,
          ),
        )
      }
    Err(_) =>
      return Err(
        SemanticError::new(
          InvalidArgument,
          "function `\{fname}`, \{target_label} has unknown type annotation `\{ty_name}`",
          err_span,
        ),
      )
  }
  match self.resolve_type_expr(ty_expr, closure_env, []) {
    Ok(exp) => Ok(exp)
    Err(e) =>
      match e.code {
        RecursionDetected | ExpansionStepsExceeded =>
          Err(SemanticError::new(e.code, e.message, err_span))
        UndefinedIdent if e.message.has_prefix("unknown imported name") =>
          Err(SemanticError::new(UndefinedIdent, e.message, err_span))
        UndefinedIdent =>
          Err(
            SemanticError::new(
              InvalidArgument,
              "function `\{fname}`, \{target_label} has unknown type annotation `\{ty_name}`",
              err_span,
            ),
          )
        _ => Err(SemanticError::new(e.code, e.message, err_span))
      }
  }
}

///|
fn Resolver::resolve_param_expected_type(
  self : Resolver,
  fname : String,
  param : @syntax.FuncParam,
  ty_name : String,
  closure_env : Env,
) -> Result[ExpectedParamType, SemanticError] {
  self.resolve_type_annotation_str(
    fname,
    "param `\{param.name}`",
    ty_name,
    closure_env,
    param.span,
  )
}

///|
fn Resolver::validate_func_return_type(
  self : Resolver,
  fname : String,
  return_ty : String?,
  closure_env : Env,
  span : @syntax.Span,
) -> Result[ExpectedParamType?, SemanticError] {
  match return_ty {
    None => Ok(None)
    Some(ty_name) =>
      match
        self.resolve_type_annotation_str(
          fname, "return type", ty_name, closure_env, span,
        ) {
        Ok(exp) => Ok(Some(exp))
        Err(e) => Err(e)
      }
  }
}

///|
fn expected_to_static_type(ty_opt : ExpectedParamType?) -> StaticExprType {
  match ty_opt {
    None => TyUnknown
    Some(ty) =>
      match unwrap_expected_alias(ty) {
        ExpInt => TyInt
        ExpFloat => TyFloat
        ExpText => TyText
        ExpBool => TyBool
        ExpDate => TyDate
        ExpTime => TyTime
        ExpTimestamp => TyTimestamp
        ExpArray(_) => TyArray
        ExpRange => TyRange
        ExpRelation => TyRelation
        ExpTuple(_, _) => TyTuple
        ExpFunc(params_opt, ret_opt) =>
          match params_opt {
            Some(ps) => {
              let pts : Array[ExpectedParamType?] = []
              for p in ps {
                pts.push(Some(p))
              }
              TyFunc(Some(make_fixed_sig(pts, ret_opt)))
            }
            None =>
              TyFunc(
                Some({
                  min_pos_params: 0,
                  max_pos_params: None,
                  param_types: None,
                  return_type: ret_opt,
                }),
              )
          }
        ExpAlias(_, _, _) => TyUnknown
      }
  }
}

///|
fn slice_static_func_sig(
  sig : StaticFuncSig,
  supplied : Int32,
) -> StaticFuncSig {
  let min_rem = if sig.min_pos_params > supplied {
    sig.min_pos_params - supplied
  } else {
    0
  }
  let max_rem : Int32? = match sig.max_pos_params {
    Some(m) => Some(if m > supplied { m - supplied } else { 0 })
    None => None
  }
  let param_rem : Array[ExpectedParamType?]? = match sig.param_types {
    Some(ps) => {
      let rest : Array[ExpectedParamType?] = []
      for i in supplied..<ps.length() {
        rest.push(ps[i])
      }
      Some(rest)
    }
    None => None
  }
  {
    min_pos_params: min_rem,
    max_pos_params: max_rem,
    param_types: param_rem,
    return_type: sig.return_type,
  }
}

///|
fn Resolver::callable_static_sig(
  self : Resolver,
  callable : Callable,
  span : @syntax.Span,
) -> Result[StaticFuncSig, SemanticError] {
  match callable {
    UserClosure(_, fname, decl_env, _, rem_pos, _, ret_ty, _) =>
      self.infer_func_static_sig(fname, rem_pos, ret_ty, decl_env, span)
    StdBuiltinPartial(spec, bound) =>
      Ok(slice_static_func_sig(std_builtin_static_sig(spec), bound.length()))
    StdCastPartial(bound) =>
      Ok(slice_static_func_sig(std_cast_static_sig(), bound.length()))
    StdTransformPartial(tr, bound_pos, _) =>
      Ok(
        slice_static_func_sig(std_transform_static_sig(tr), bound_pos.length()),
      )
  }
}

///|
/// Partially apply positional and named arguments onto a `UserClosure` without
/// entering the body (so `bid` is NOT added to `active_calls` yet).
fn Resolver::apply_partial_user_closure(
  self : Resolver,
  bid : Int32,
  fname : String,
  decl_env : Env,
  bound_env : Env,
  rem_pos : Array[@syntax.FuncParam],
  rem_named : Array[@syntax.FuncParam],
  return_ty : String?,
  body : @syntax.Expr,
  args : Array[BoundExpr],
  named_args : Array[@syntax.NamedArg],
  caller_ctx : EvalCtx,
  shadow : StaticFrameShadow,
  validate_types : Bool,
  span : @syntax.Span,
) -> Result[Callable, SemanticError] {
  match self.step(span) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let child_env = Env::new(Some(bound_env))
  for i in 0..<args.length() {
    if validate_types {
      let arg_ctx : EvalCtx = {
        env: args[i].env,
        active_calls: args[i].active_calls,
        active_vars: args[i].active_vars,
      }
      match
        self.validate_param_expr_type(
          fname,
          rem_pos[i],
          decl_env,
          args[i].expr,
          arg_ctx,
          shadow,
        ) {
        Ok(_) => ()
        Err(e) => return Err(e)
      }
    }
    child_env.bindings.set(rem_pos[i].name, Param(args[i]))
  }
  let provided_named : Map[String, @syntax.Expr] = Map([])
  for na in named_args {
    if provided_named.contains(na.name) {
      return Err(
        SemanticError::new(
          DuplicateNamedArg,
          "duplicate named argument `\{na.name}` in call to `\{fname}`",
          na.span,
        ),
      )
    }
    let mut matched_param : @syntax.FuncParam? = None
    for np in rem_named {
      if np.name == na.name {
        matched_param = Some(np)
        break
      }
    }
    match matched_param {
      None =>
        return Err(
          SemanticError::new(
            UnknownNamedArg,
            "unknown named argument `\{na.name}` in call to `\{fname}`",
            na.span,
          ),
        )
      Some(np) => {
        if validate_types {
          match
            self.validate_param_expr_type(
              fname,
              np,
              decl_env,
              na.value,
              caller_ctx,
              shadow,
            ) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
        }
        provided_named.set(na.name, na.value)
        child_env.bindings.set(
          na.name,
          Param({
            expr: na.value,
            env: caller_ctx.env,
            active_calls: caller_ctx.active_calls,
            active_vars: caller_ctx.active_vars,
          }),
        )
      }
    }
  }
  let next_pos : Array[@syntax.FuncParam] = []
  for i in args.length()..<rem_pos.length() {
    next_pos.push(rem_pos[i])
  }
  let next_named : Array[@syntax.FuncParam] = []
  for np in rem_named {
    if !provided_named.contains(np.name) {
      next_named.push(np)
    }
  }
  Ok(
    UserClosure(
      bid, fname, decl_env, child_env, next_pos, next_named, return_ty, body,
    ),
  )
}

///|
/// Resolve an arbitrary expression (`Ident`, `Func`, `Var(Let)`, `Param`, or
/// curried/partially-applied `FuncCall`) into a `Callable`, tracking `active_vars`
/// and `self.step(span)` for cycle and expansion safety.
fn Resolver::resolve_callable(
  self : Resolver,
  expr : @syntax.Expr,
  ctx : EvalCtx,
  shadow : StaticFrameShadow,
) -> Result[Callable?, SemanticError] {
  self.resolve_callable_inner(expr, ctx, shadow, true)
}

///|
fn Resolver::resolve_callable_inner(
  self : Resolver,
  expr : @syntax.Expr,
  ctx : EvalCtx,
  shadow : StaticFrameShadow,
  validate_types : Bool,
) -> Result[Callable?, SemanticError] {
  let u = strip_parens(expr)
  match u.kind {
    Func(pos_p, named_p, ret_ty, body) =>
      Ok(
        Some(
          UserClosure(
            -1,
            "<lambda>",
            ctx.env,
            ctx.env,
            pos_p,
            named_p,
            ret_ty,
            body,
          ),
        ),
      )
    Ident(parts) => {
      if parts.length() == 1 {
        match ctx.env.lookup(parts) {
          Some(Param(bound)) => {
            match self.step(u.span) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
            let bound_ctx : EvalCtx = {
              env: bound.env,
              active_calls: bound.active_calls,
              active_vars: bound.active_vars,
            }
            return self.resolve_callable_inner(
              bound.expr,
              bound_ctx,
              shadow,
              validate_types,
            )
          }
          _ => ()
        }
        if !validate_types && shadow.shadows_single(parts[0]) {
          return Ok(None)
        }
      }
      match self.resolve_env_lookup(ctx.env, parts, u.span) {
        Ok(Some(User(Func(bid, fname, pos_p, named_p, ret_ty, body, fenv)))) =>
          Ok(
            Some(
              UserClosure(bid, fname, fenv, fenv, pos_p, named_p, ret_ty, body),
            ),
          )
        Ok(Some(User(Var(bid, vname, vexpr, Let, venv, _)))) => {
          if ctx.active_vars.contains(bid) {
            return Err(
              SemanticError::new(
                RecursionDetected,
                "cyclic variable expansion detected for `\{vname}`",
                u.span,
              ),
            )
          }
          match self.step(u.span) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
          let next_vars = ctx.active_vars.copy()
          next_vars.push(bid)
          let var_ctx : EvalCtx = {
            env: venv,
            active_calls: ctx.active_calls,
            active_vars: next_vars,
          }
          self.resolve_callable_inner(vexpr, var_ctx, shadow, validate_types)
        }
        Ok(Some(StdBuiltin(spec))) => Ok(Some(StdBuiltinPartial(spec, [])))
        Ok(Some(StdCast)) => Ok(Some(StdCastPartial([])))
        Ok(Some(StdTransform(tr))) => Ok(Some(StdTransformPartial(tr, [], [])))
        Ok(Some(_)) => Ok(None)
        Ok(None) =>
          if is_cast_ident(parts) {
            Ok(Some(StdCastPartial([])))
          } else {
            match lookup_builtin(parts) {
              Some(spec) => Ok(Some(StdBuiltinPartial(spec, [])))
              None =>
                match lookup_transform_name(parts) {
                  Some(tr) => Ok(Some(StdTransformPartial(tr, [], [])))
                  None => Ok(None)
                }
            }
          }
        Err(e) => Err(e)
      }
    }
    FuncCall(callee, raw_args, named_args) => {
      match self.step(u.span) {
        Ok(_) => ()
        Err(e) => return Err(e)
      }
      let base = match
        self.resolve_callable_inner(callee, ctx, shadow, validate_types) {
        Ok(Some(c)) => c
        Ok(None) => return Ok(None)
        Err(e) => return Err(e)
      }
      let bound_args : Array[BoundExpr] = []
      for a in raw_args {
        bound_args.push({
          expr: a,
          env: ctx.env,
          active_calls: ctx.active_calls,
          active_vars: ctx.active_vars,
        })
      }
      match base {
        UserClosure(
          bid,
          fname,
          decl_env,
          bound_env,
          rem_pos,
          rem_named,
          ret_ty,
          body,
        ) =>
          if bound_args.length() < rem_pos.length() {
            match
              self.apply_partial_user_closure(
                bid,
                fname,
                decl_env,
                bound_env,
                rem_pos,
                rem_named,
                ret_ty,
                body,
                bound_args,
                named_args,
                ctx,
                shadow,
                validate_types,
                u.span,
              ) {
              Ok(next_c) => Ok(Some(next_c))
              Err(e) => Err(e)
            }
          } else if bound_args.length() == rem_pos.length() {
            // Saturated call in callable position: only resolves further if the body itself
            // evaluates to a function/callable (e.g. `let mk = a -> (b -> a + b); mk 1`).
            if !validate_types {
              return Ok(None)
            }
            if bid >= 0 && ctx.active_calls.contains(bid) {
              return Err(
                SemanticError::new(
                  RecursionDetected,
                  "recursive call detected for function `\{fname}`",
                  u.span,
                ),
              )
            }
            match self.enter_call(u.span) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
            let partial_res = self.apply_partial_user_closure(
              bid,
              fname,
              decl_env,
              bound_env,
              rem_pos,
              rem_named,
              ret_ty,
              body,
              bound_args,
              named_args,
              ctx,
              shadow,
              true,
              u.span,
            )
            let final_res = match partial_res {
              Err(e) => Err(e)
              Ok(
                UserClosure(
                  _,
                  _,
                  c_decl_env,
                  c_bound_env,
                  _,
                  unbound_named,
                  c_ret_ty,
                  c_body,
                ),
              ) => {
                let body_calls = ctx.active_calls.copy()
                if bid >= 0 {
                  body_calls.push(bid)
                }
                let mut def_err : SemanticError? = None
                for np in unbound_named {
                  match np.default_value {
                    Some(def_expr) =>
                      c_bound_env.bindings.set(
                        np.name,
                        Param({
                          expr: def_expr,
                          env: c_decl_env,
                          active_calls: body_calls,
                          active_vars: ctx.active_vars,
                        }),
                      )
                    None => {
                      def_err = Some(
                        SemanticError::new(
                          InvalidArgument,
                          "missing default value for named parameter `\{np.name}`",
                          np.span,
                        ),
                      )
                      break
                    }
                  }
                }
                match def_err {
                  Some(e) => Err(e)
                  None =>
                    match
                      self.validate_func_return_type(
                        fname,
                        c_ret_ty,
                        c_decl_env,
                        u.span,
                      ) {
                      Err(e) => Err(e)
                      Ok(_) => {
                        let body_ctx : EvalCtx = {
                          env: c_bound_env,
                          active_calls: body_calls,
                          active_vars: ctx.active_vars,
                        }
                        self.resolve_callable_inner(
                          c_body, body_ctx, shadow, validate_types,
                        )
                      }
                    }
                }
              }
              Ok(_) => Ok(None)
            }
            self.leave_call()
            final_res
          } else {
            Ok(None)
          }
        StdBuiltinPartial(spec, prev_bound) => {
          if !named_args.is_empty() {
            return Err(
              SemanticError::new(
                UnknownNamedArg,
                "built-in function `\{spec.canonical}` does not accept named argument `\{named_args[0].name}`",
                named_args[0].span,
              ),
            )
          }
          let merged = prev_bound.copy()
          for ba in bound_args {
            merged.push(ba)
          }
          match spec.max_args {
            Some(max_n) if merged.length() < max_n =>
              Ok(Some(StdBuiltinPartial(spec, merged)))
            None => Ok(Some(StdBuiltinPartial(spec, merged)))
            _ => Ok(None)
          }
        }
        StdCastPartial(prev_bound) => {
          if !named_args.is_empty() {
            return Err(
              SemanticError::new(
                UnknownNamedArg,
                "`as` does not accept named argument `\{named_args[0].name}`",
                named_args[0].span,
              ),
            )
          }
          let merged = prev_bound.copy()
          for ba in bound_args {
            merged.push(ba)
          }
          if merged.length() < 2 {
            Ok(Some(StdCastPartial(merged)))
          } else {
            Ok(None)
          }
        }
        StdTransformPartial(tr, prev_pos, prev_named) => {
          let merged_pos = prev_pos.copy()
          for ba in bound_args {
            merged_pos.push(ba)
          }
          let merged_named = prev_named.copy()
          for na in named_args {
            merged_named.push({
              name: na.name,
              expr: na.value,
              ctx,
              span: na.span,
            })
          }
          Ok(Some(StdTransformPartial(tr, merged_pos, merged_named)))
        }
      }
    }
    _ => Ok(None)
  }
}

///|
fn Resolver::infer_func_static_sig(
  self : Resolver,
  fname : String,
  pos_params : Array[@syntax.FuncParam],
  return_ty : String?,
  closure_env : Env,
  span : @syntax.Span,
) -> Result[StaticFuncSig, SemanticError] {
  let resolved_params : Array[ExpectedParamType?] = []
  for p in pos_params {
    match p.ty {
      Some(ty_name) =>
        match self.resolve_param_expected_type(fname, p, ty_name, closure_env) {
          Ok(exp) => resolved_params.push(Some(exp))
          Err(e) => return Err(e)
        }
      None => resolved_params.push(None)
    }
  }
  let resolved_ret : ExpectedParamType? = match return_ty {
    Some(ty_name) =>
      match
        self.resolve_type_annotation_str(
          fname, "return type", ty_name, closure_env, span,
        ) {
        Ok(exp) => Some(exp)
        Err(e) => return Err(e)
      }
    None => None
  }
  let n : Int32 = pos_params.length()
  Ok({
    min_pos_params: n,
    max_pos_params: Some(n),
    param_types: Some(resolved_params),
    return_type: resolved_ret,
  })
}

///|

///|
/// Exact `prqlc 0.13.14` static signatures for `std.as`, `std.*` transforms, and `std.*` builtins.
fn make_fixed_sig(
  param_types : Array[ExpectedParamType?],
  return_type : ExpectedParamType?,
) -> StaticFuncSig {
  let n : Int32 = param_types.length()
  {
    min_pos_params: n,
    max_pos_params: Some(n),
    param_types: Some(param_types),
    return_type,
  }
}

///|
fn std_cast_static_sig() -> StaticFuncSig {
  // std.as : func ? ? -> ?
  make_fixed_sig([None, None], None)
}

///|
fn std_transform_static_sig(name : String) -> StaticFuncSig {
  let rel_transform_ty = ExpFunc(Some([ExpRelation]), Some(ExpRelation))
  match name {
    "from" => make_fixed_sig([Some(ExpRelation)], Some(ExpRelation))
    "from_text" | "read_csv" | "read_parquet" | "read_json" =>
      make_fixed_sig([Some(ExpText)], Some(ExpRelation))
    "filter" =>
      make_fixed_sig([Some(ExpBool), Some(ExpRelation)], Some(ExpRelation))
    "select" | "derive" | "sort" | "take" | "aggregate" =>
      make_fixed_sig([None, Some(ExpRelation)], Some(ExpRelation))
    "append" | "remove" | "intersect" =>
      make_fixed_sig([Some(ExpRelation), Some(ExpRelation)], Some(ExpRelation))
    "window" | "loop" =>
      make_fixed_sig(
        [Some(rel_transform_ty), Some(ExpRelation)],
        Some(ExpRelation),
      )
    "group" =>
      make_fixed_sig(
        [None, Some(rel_transform_ty), Some(ExpRelation)],
        Some(ExpRelation),
      )
    "join" =>
      make_fixed_sig(
        [Some(ExpRelation), Some(ExpBool), Some(ExpRelation)],
        Some(ExpRelation),
      )
    _ => make_fixed_sig([None, Some(ExpRelation)], Some(ExpRelation))
  }
}

///|
fn std_builtin_static_sig(spec : BuiltinSpec) -> StaticFuncSig {
  let arr_ty = ExpArray(None)
  match spec.canonical {
    "std.count" => make_fixed_sig([Some(arr_ty)], Some(ExpInt))
    "std.sum"
    | "std.average"
    | "std.min"
    | "std.max"
    | "std.stddev"
    | "std.first"
    | "std.last"
    | "std.rank"
    | "std.rank_dense"
    | "std.row_number" => make_fixed_sig([Some(arr_ty)], None)
    "std.any" | "std.every" => make_fixed_sig([Some(arr_ty)], Some(ExpBool))
    "std.lag" | "std.lead" => make_fixed_sig([Some(ExpInt), Some(arr_ty)], None)
    "std.coalesce" => make_fixed_sig([None, None], None)
    "std.in" => make_fixed_sig([None, None], Some(ExpBool))
    "std.math.abs"
    | "std.math.sqrt"
    | "std.math.ln"
    | "std.math.log10"
    | "std.math.exp"
    | "std.math.cos"
    | "std.math.sin"
    | "std.math.tan"
    | "std.math.acos"
    | "std.math.asin"
    | "std.math.atan"
    | "std.math.degrees"
    | "std.math.radians" => make_fixed_sig([None], None)
    "std.math.pi" => make_fixed_sig([], Some(ExpFloat))
    "std.math.floor" | "std.math.ceil" => make_fixed_sig([None], Some(ExpInt))
    "std.math.round" | "std.math.pow" | "std.math.log" =>
      make_fixed_sig([None, None], None)
    "std.text.lower"
    | "std.text.upper"
    | "std.text.trim"
    | "std.text.ltrim"
    | "std.text.rtrim" => make_fixed_sig([None], Some(ExpText))
    "std.text.length" => make_fixed_sig([None], Some(ExpInt))
    "std.text.extract" =>
      make_fixed_sig([Some(ExpInt), Some(ExpInt), None], Some(ExpText))
    "std.text.replace" =>
      make_fixed_sig([Some(ExpText), Some(ExpText), None], Some(ExpText))
    "std.text.starts_with" | "std.text.contains" | "std.text.ends_with" =>
      make_fixed_sig([Some(ExpText), None], Some(ExpBool))
    "std.date.to_text" => make_fixed_sig([Some(ExpText), None], Some(ExpText))
    "std.regex" => make_fixed_sig([Some(ExpText), Some(ExpText)], Some(ExpBool))
    "std.concat" =>
      {
        min_pos_params: spec.min_args,
        max_pos_params: spec.max_args,
        param_types: None,
        return_type: Some(ExpText),
      }
    _ =>
      {
        min_pos_params: spec.min_args,
        max_pos_params: spec.max_args,
        param_types: None,
        return_type: None,
      }
  }
}

///|
fn Resolver::expected_types_compatible_inner(
  self : Resolver,
  expected : ExpectedParamType,
  actual : ExpectedParamType,
  memo : Map[(Int32, Int32), Bool],
  span : @syntax.Span,
) -> Result[Bool, SemanticError] {
  match self.step(span) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  match (expected, actual) {
    (ExpAlias(b1, _, inner1), ExpAlias(b2, _, inner2)) => {
      if b1 == b2 {
        return Ok(true)
      }
      let key = (b1, b2)
      match memo.get(key) {
        Some(res) => return Ok(res)
        None => ()
      }
      // Guard against any hypothetical cycle while computing.
      memo.set(key, true)
      let res = match
        self.expected_types_compatible_inner(inner1, inner2, memo, span) {
        Ok(r) => r
        Err(e) => return Err(e)
      }
      memo.set(key, res)
      return Ok(res)
    }
    (ExpAlias(_, _, inner1), _) =>
      return self.expected_types_compatible_inner(inner1, actual, memo, span)
    (_, ExpAlias(_, _, inner2)) =>
      return self.expected_types_compatible_inner(expected, inner2, memo, span)
    _ => ()
  }
  match (expected, actual) {
    (ExpInt, ExpInt)
    | (ExpFloat, ExpFloat)
    | (ExpText, ExpText)
    | (ExpBool, ExpBool)
    | (ExpDate, ExpDate)
    | (ExpTime, ExpTime)
    | (ExpTimestamp, ExpTimestamp)
    | (ExpRange, ExpRange)
    | (ExpRelation, ExpRelation) => Ok(true)
    (ExpArray(None), ExpArray(_)) | (ExpArray(_), ExpArray(None)) => Ok(true)
    (ExpArray(None), ExpRelation) | (ExpRelation, ExpArray(None)) => Ok(true)
    (ExpArray(Some(e1)), ExpArray(Some(e2))) =>
      self.expected_types_compatible_inner(e1, e2, memo, span)
    (ExpArray(Some(elem)), ExpRelation) | (ExpRelation, ExpArray(Some(elem))) =>
      Ok(unwrap_expected_alias(elem) is ExpTuple(_, _))
    (ExpTuple(None, _), ExpTuple(_, _)) | (ExpTuple(_, _), ExpTuple(None, _)) =>
      Ok(true)
    (ExpTuple(Some(f1), w1), ExpTuple(Some(f2), w2)) => {
      if !w1 && !w2 && f1.length() != f2.length() {
        return Ok(false)
      }
      if !w1 && f2.length() > f1.length() {
        return Ok(false)
      }
      if !w2 && f1.length() > f2.length() {
        return Ok(false)
      }
      let min_len = if f1.length() < f2.length() {
        f1.length()
      } else {
        f2.length()
      }
      for i in 0..<min_len {
        match
          self.expected_types_compatible_inner(f1[i].1, f2[i].1, memo, span) {
          Ok(true) => ()
          Ok(false) => return Ok(false)
          Err(e) => return Err(e)
        }
      }
      Ok(true)
    }
    (ExpFunc(None, None), ExpFunc(_, _))
    | (ExpFunc(_, _), ExpFunc(None, None)) => Ok(true)
    (ExpFunc(p1, r1), ExpFunc(p2, r2)) => {
      let a1 : Array[ExpectedParamType] = match p1 {
        Some(ps) => ps
        None => []
      }
      let a2 : Array[ExpectedParamType] = match p2 {
        Some(ps) => ps
        None => []
      }
      if a1.length() != a2.length() {
        return Ok(false)
      }
      for i in 0..<a1.length() {
        match self.expected_types_compatible_inner(a1[i], a2[i], memo, span) {
          Ok(true) => ()
          Ok(false) => return Ok(false)
          Err(e) => return Err(e)
        }
      }
      match (r1, r2) {
        (Some(rt1), Some(rt2)) =>
          self.expected_types_compatible_inner(rt1, rt2, memo, span)
        _ => Ok(true)
      }
    }
    _ => Ok(false)
  }
}

///|
fn Resolver::expected_types_compatible(
  self : Resolver,
  expected : ExpectedParamType,
  actual : ExpectedParamType,
  span : @syntax.Span,
) -> Result[Bool, SemanticError] {
  let memo : Map[(Int32, Int32), Bool] = Map([])
  self.expected_types_compatible_inner(expected, actual, memo, span)
}

///|
fn format_expected_type_diag(
  raw_ty_opt : String?,
  expected : ExpectedParamType,
) -> String {
  match raw_ty_opt {
    Some(raw_ty) => {
      let exp_str = expected.as_str()
      if raw_ty == exp_str || raw_ty == "std." + exp_str {
        "`\{raw_ty}`"
      } else {
        "`\{raw_ty}` (expands to `\{exp_str}`)"
      }
    }
    None =>
      match expected {
        ExpAlias(_, alias_name, _) => {
          let exp_str = expected.as_str()
          if alias_name == exp_str {
            "`\{alias_name}`"
          } else {
            "`\{alias_name}` (expands to `\{exp_str}`)"
          }
        }
        _ => "`\{expected.as_str()}`"
      }
  }
}

///|
fn Resolver::static_type_matches(
  self : Resolver,
  expected : ExpectedParamType,
  actual : StaticExprType,
  span : @syntax.Span,
) -> Result[Bool, SemanticError] {
  let exp_u = unwrap_expected_alias(expected)
  match (exp_u, actual) {
    (_, TyUnknown) => Ok(true)
    (ExpInt, TyInt | TyNull) => Ok(true)
    (ExpFloat, TyFloat | TyNull) => Ok(true)
    (ExpText, TyText | TyNull) => Ok(true)
    (ExpBool, TyBool | TyNull) => Ok(true)
    (ExpDate, TyDate | TyNull) => Ok(true)
    (ExpTime, TyTime | TyNull) => Ok(true)
    (ExpTimestamp, TyTimestamp | TyNull) => Ok(true)
    (ExpArray(Some(elem)), TyRelation | TyInlineTable | TyArray | TyNull) =>
      match actual {
        TyRelation => Ok(unwrap_expected_alias(elem) is ExpTuple(_, _))
        _ => Ok(true)
      }
    (ExpArray(None), TyArray | TyInlineTable | TyRelation | TyNull) => Ok(true)
    (ExpTuple(_, _), TyTuple | TyNull) => Ok(true)
    (ExpRange, TyRange | TyNull) => Ok(true)
    (ExpFunc(_, _), TyNull) => Ok(true)
    (ExpFunc(None, None), TyFunc(_)) => Ok(true)
    (ExpFunc(exp_params_opt, exp_ret_opt), TyFunc(sig_opt)) =>
      match sig_opt {
        None => Ok(true)
        Some(sig) => {
          let expected_arity : Int32 = match exp_params_opt {
            Some(ps) => ps.length()
            None => 0
          }
          if expected_arity < sig.min_pos_params {
            return Ok(false)
          }
          match sig.max_pos_params {
            Some(max_p) if expected_arity > max_p => return Ok(false)
            _ => ()
          }
          match (exp_params_opt, sig.param_types) {
            (Some(exp_ps), Some(act_ps)) =>
              for i in 0..<exp_ps.length() {
                if i < act_ps.length() {
                  match act_ps[i] {
                    Some(act_p) =>
                      match
                        self.expected_types_compatible(exp_ps[i], act_p, span) {
                        Ok(true) => ()
                        Ok(false) => return Ok(false)
                        Err(e) => return Err(e)
                      }
                    None => ()
                  }
                }
              }
            _ => ()
          }
          match (exp_ret_opt, sig.return_type) {
            (Some(exp_r), Some(act_r)) =>
              self.expected_types_compatible(exp_r, act_r, span)
            _ => Ok(true)
          }
        }
      }
    (ExpRelation, TyRelation | TyInlineTable) => Ok(true)
    _ => Ok(false)
  }
}

///|
/// Active frame-column visibility context used by `infer_static_expr_type` so
/// explicit frame columns shadowing an outer `let` never trigger false positives.
priv enum StaticFrameShadow {
  NoShadow
  SingleFrame(Frame)
  JoinFrames(Frame, Frame)
}

///|
fn StaticFrameShadow::shadows_single(
  self : StaticFrameShadow,
  name : String,
) -> Bool {
  match self {
    NoShadow => false
    SingleFrame(frame) =>
      match frame.find_single(name) {
        FoundSingle(_, _, _) | Ambiguous(_) => true
        _ => false
      }
    JoinFrames(left, right) =>
      match lookup_join_single(left, right, name) {
        FoundSingle(_, _, _) | Ambiguous(_) => true
        _ => false
      }
  }
}

///|
fn Resolver::is_relation_producer_call(
  self : Resolver,
  callee : @syntax.Expr,
  ctx : EvalCtx,
) -> Result[Bool, SemanticError] {
  let callee_u = strip_parens(callee)
  match callee_u.kind {
    Ident(parts) =>
      match self.resolve_env_lookup(ctx.env, parts, callee_u.span) {
        Ok(
          Some(
            StdTransform(
              "from"
              | "from_text"
              | "read_csv"
              | "read_parquet"
              | "read_json",
            ),
          ),
        ) => Ok(true)
        Ok(Some(_)) => Ok(false)
        Ok(None) =>
          match lookup_transform_name(parts) {
            Some(
              "from"
              | "from_text"
              | "read_csv"
              | "read_parquet"
              | "read_json",
            ) => Ok(true)
            _ => Ok(false)
          }
        Err(e) => Err(e)
      }
    _ => Ok(false)
  }
}

///|
/// Pure read-only static type inference over PRQL AST + `Env` (never calls `lower_expr`,
/// never allocates columns/tables, and never mutates `transforms` or `Frame`).
fn Resolver::infer_static_expr_type(
  self : Resolver,
  expr : @syntax.Expr,
  ctx : EvalCtx,
  shadow : StaticFrameShadow,
  visited_vars : Array[Int32],
  prefer_func~ : Bool = false,
) -> Result[StaticExprType, SemanticError] {
  let u = strip_parens(expr)
  match self.enter_eval_depth(u.span) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let res = self.infer_static_expr_type_inner(
    u,
    ctx,
    shadow,
    visited_vars,
    prefer_func~,
  )
  self.leave_eval_depth()
  res
}

///|
fn Resolver::infer_static_expr_type_inner(
  self : Resolver,
  u_init : @syntax.Expr,
  ctx_init : EvalCtx,
  shadow : StaticFrameShadow,
  visited_vars : Array[Int32],
  prefer_func~ : Bool = false,
) -> Result[StaticExprType, SemanticError] {
  // Iteratively unwrap pure scalar `let` alias chains in O(1) stack depth and 1 eval_depth
  // frame, preserving lexical environments, column shadowing, `this.*`/`that.*` relation
  // scoping, cycle detection, and step accounting.
  let mut u = u_init
  let mut ctx = ctx_init
  let extra_visited : Array[Int32] = []
  while true {
    match u.kind {
      Ident(parts) => {
        if parts.is_empty() {
          return Ok(TyUnknown)
        }
        if parts.length() == 1 {
          let single = parts[0]
          if single == "*" || single == "this" || single == "that" {
            return Ok(TyUnknown)
          }
          match ctx.env.lookup(parts) {
            Some(Param(bound)) => {
              match self.step(u.span) {
                Ok(_) => ()
                Err(e) => return Err(e)
              }
              let next_visited = if extra_visited.is_empty() {
                visited_vars
              } else {
                let merged = visited_vars.copy()
                for id in extra_visited {
                  merged.push(id)
                }
                merged
              }
              let bound_ctx : EvalCtx = {
                env: bound.env,
                active_calls: bound.active_calls,
                active_vars: bound.active_vars,
              }
              return self.infer_static_expr_type(
                bound.expr,
                bound_ctx,
                shadow,
                next_visited,
                prefer_func~,
              )
            }
            Some(CurrentRelation) => return Ok(TyRelation)
            _ => ()
          }
          if shadow.shadows_single(single) {
            return Ok(TyUnknown)
          }
        } else if parts[0] == "this" || parts[0] == "that" {
          return Ok(TyUnknown)
        }
        match self.resolve_env_lookup(ctx.env, parts, u.span) {
          Ok(Some(User(CurrentRelation))) => return Ok(TyRelation)
          Ok(Some(User(Func(_, fname, pos_p, _, ret_ty, _, fenv)))) =>
            return match
              self.infer_func_static_sig(fname, pos_p, ret_ty, fenv, u.span) {
              Ok(sig) => Ok(TyFunc(Some(sig)))
              Err(e) => Err(e)
            }
          Ok(Some(StdBuiltin(spec))) =>
            return if spec.min_args == 0 && spec.max_args == Some(0) {
              Ok(
                expected_to_static_type(
                  std_builtin_static_sig(spec).return_type,
                ),
              )
            } else {
              Ok(TyFunc(Some(std_builtin_static_sig(spec))))
            }
          Ok(Some(StdTransform(tr_name))) =>
            return Ok(TyFunc(Some(std_transform_static_sig(tr_name))))
          Ok(Some(StdCast)) => return Ok(TyFunc(Some(std_cast_static_sig())))
          Ok(Some(User(Var(bid, _, vexpr, vkind, venv, _)))) =>
            if vkind == Into {
              return Ok(TyRelation)
            } else if visited_vars.contains(bid) || extra_visited.contains(bid) {
              return Ok(TyUnknown)
            } else {
              match self.step(u.span) {
                Ok(_) => ()
                Err(e) => return Err(e)
              }
              extra_visited.push(bid)
              u = strip_parens(vexpr)
              ctx = {
                env: venv,
                active_calls: ctx.active_calls,
                active_vars: ctx.active_vars,
              }
              continue
            }
          Ok(Some(User(TypeDef(_, tname, _, _, _)))) =>
            return Err(
              SemanticError::new(
                InvalidArgument,
                "type `\{tname}` cannot be used as a value",
                u.span,
              ),
            )
          Ok(Some(StdType(_))) =>
            return Err(
              SemanticError::new(
                InvalidArgument,
                "type `\{join_parts(parts)}` cannot be used as a value",
                u.span,
              ),
            )
          Err(e) => return Err(e)
          Ok(None) if parts.length() >= 2 =>
            return match lookup_builtin(parts) {
              Some(spec) =>
                if spec.min_args == 0 && spec.max_args == Some(0) {
                  Ok(
                    expected_to_static_type(
                      std_builtin_static_sig(spec).return_type,
                    ),
                  )
                } else {
                  Ok(TyFunc(Some(std_builtin_static_sig(spec))))
                }
              None => Ok(TyUnknown)
            }
          _ => return Ok(TyUnknown)
        }
      }
      _ => break
    }
  }
  let effective_visited = if extra_visited.is_empty() {
    visited_vars
  } else {
    let merged = visited_vars.copy()
    for id in extra_visited {
      merged.push(id)
    }
    merged
  }
  match u.kind {
    Literal(lit) =>
      match lit {
        Int(_) => Ok(TyInt)
        Float(_) => Ok(TyFloat)
        String(_) | RawString(_) => Ok(TyText)
        Bool(_) => Ok(TyBool)
        Date(_) => Ok(TyDate)
        Time(_) => Ok(TyTime)
        Timestamp(_) => Ok(TyTimestamp)
        Null => Ok(TyNull)
        ValueAndUnit(_, _) => Ok(TyUnknown)
      }
    FString(_) => Ok(TyText)
    SString(_) | Param(_) => Ok(TyUnknown)
    Range(_, _) => Ok(TyRange)
    Tuple(_) => Ok(TyTuple)
    Array(items) =>
      if !items.is_empty() && strip_parens(items[0]).kind is Tuple(_) {
        Ok(TyInlineTable)
      } else {
        Ok(TyArray)
      }
    Unary(op, inner) =>
      match op {
        Neg | Pos =>
          match
            self.infer_static_expr_type(inner, ctx, shadow, effective_visited) {
            Ok(TyInt) => Ok(TyInt)
            Ok(TyFloat) => Ok(TyFloat)
            Ok(_) => Ok(TyUnknown)
            Err(e) => Err(e)
          }
        Not | EqSelf => Ok(TyBool)
      }
    Binary(op, _, _) =>
      match op {
        Eq | Ne | Lt | Lte | Gt | Gte | And | Or | RegexSearch => Ok(TyBool)
        _ => Ok(TyUnknown)
      }
    Case(branches) => {
      if branches.is_empty() {
        return Ok(TyUnknown)
      }
      let mut common : StaticExprType? = None
      for br in branches {
        let ty = match
          self.infer_static_expr_type(
            br.value,
            ctx,
            shadow,
            effective_visited,
            prefer_func~,
          ) {
          Ok(t) => t
          Err(e) => return Err(e)
        }
        if ty is TyNull {
          continue
        }
        if ty is TyUnknown {
          return Ok(TyUnknown)
        }
        match common {
          None => common = Some(ty)
          Some(prev) =>
            if !static_expr_types_equal_for_case(prev, ty) {
              return Ok(TyUnknown)
            }
        }
      }
      match common {
        Some(t) => Ok(t)
        None => Ok(TyNull)
      }
    }
    Ident(_) => Ok(TyUnknown)
    FuncCall(callee, args, _) =>
      match self.is_relation_producer_call(callee, ctx) {
        Ok(true) => Ok(TyRelation)
        Ok(false) => {
          let static_ctx : EvalCtx = {
            env: ctx.env,
            active_calls: ctx.active_calls,
            active_vars: effective_visited,
          }
          match self.resolve_callable_inner(callee, static_ctx, shadow, false) {
            Ok(Some(callable)) => {
              let sig = match self.callable_static_sig(callable, u.span) {
                Ok(s) => s
                Err(e) => return Err(e)
              }
              let supplied = args.length()
              let is_partial = match callable {
                UserClosure(_, _, _, _, rem_pos, _, _, _) =>
                  supplied < rem_pos.length()
                StdBuiltinPartial(spec, prev) => {
                  let total = prev.length() + supplied
                  let target_arity = if prefer_func {
                    match spec.max_args {
                      Some(max_n) => max_n
                      None => spec.min_args
                    }
                  } else {
                    spec.min_args
                  }
                  total < target_arity
                }
                StdCastPartial(prev) => prev.length() + supplied < 2
                StdTransformPartial(_, prev_pos, _) =>
                  prev_pos.length() + supplied < sig.min_pos_params
              }
              if is_partial {
                Ok(TyFunc(Some(slice_static_func_sig(sig, supplied))))
              } else {
                Ok(expected_to_static_type(sig.return_type))
              }
            }
            Ok(None) => Ok(TyUnknown)
            Err(e) => Err(e)
          }
        }
        Err(e) => Err(e)
      }
    Pipeline(stages) =>
      if stages.is_empty() {
        Ok(TyUnknown)
      } else if stages.length() >= 2 {
        match self.match_piped_from_text_stage(stages[0], stages[1], ctx) {
          Ok(Some(_)) => Ok(TyRelation)
          Ok(None) =>
            match self.match_piped_read_file_stage(stages[0], stages[1], ctx) {
              Ok(Some(_)) => Ok(TyRelation)
              Ok(None) =>
                match
                  self.infer_static_expr_type(
                    stages[0],
                    ctx,
                    shadow,
                    effective_visited,
                  ) {
                  Ok(TyRelation | TyInlineTable) => Ok(TyRelation)
                  Ok(_) => {
                    // Scalar pipeline `a | f ...`: infer return type of the final stage.
                    let last_u = strip_parens(stages[stages.length() - 1])
                    let (callee, extra_args) = match last_u.kind {
                      FuncCall(c, a, _) => (c, a.length() + 1)
                      Ident(_) | Func(_, _, _, _) => (last_u, 1)
                      _ => return Ok(TyUnknown)
                    }
                    let static_ctx : EvalCtx = {
                      env: ctx.env,
                      active_calls: ctx.active_calls,
                      active_vars: effective_visited,
                    }
                    match
                      self.resolve_callable_inner(
                        callee, static_ctx, shadow, false,
                      ) {
                      Ok(Some(callable)) =>
                        match self.callable_static_sig(callable, last_u.span) {
                          Ok(sig) => {
                            let is_partial = match callable {
                              UserClosure(_, _, _, _, rem_pos, _, _, _) =>
                                extra_args < rem_pos.length()
                              StdBuiltinPartial(spec, prev) => {
                                let total = prev.length() + extra_args
                                let target_arity = if prefer_func {
                                  match spec.max_args {
                                    Some(max_n) => max_n
                                    None => spec.min_args
                                  }
                                } else {
                                  spec.min_args
                                }
                                total < target_arity
                              }
                              StdCastPartial(prev) =>
                                prev.length() + extra_args < 2
                              StdTransformPartial(_, prev_pos, _) =>
                                prev_pos.length() + extra_args <
                                sig.min_pos_params
                            }
                            if is_partial {
                              Ok(
                                TyFunc(
                                  Some(slice_static_func_sig(sig, extra_args)),
                                ),
                              )
                            } else {
                              Ok(expected_to_static_type(sig.return_type))
                            }
                          }
                          Err(e) => Err(e)
                        }
                      Ok(None) => Ok(TyUnknown)
                      Err(e) => Err(e)
                    }
                  }
                  Err(e) => Err(e)
                }
              Err(e) => Err(e)
            }
          Err(e) => Err(e)
        }
      } else {
        match
          self.infer_static_expr_type(
            stages[0],
            ctx,
            shadow,
            effective_visited,
            prefer_func~,
          ) {
          Ok(TyRelation | TyInlineTable) => Ok(TyRelation)
          Ok(other) => Ok(other)
          Err(e) => Err(e)
        }
      }
    Func(pos_p, _, ret_ty, _) =>
      match
        self.infer_func_static_sig("<lambda>", pos_p, ret_ty, ctx.env, u.span) {
        Ok(sig) => Ok(TyFunc(Some(sig)))
        Err(e) => Err(e)
      }
    Assign(_, _) | Paren(_) => Ok(TyUnknown)
  }
}

///|
/// Unwrap parentheses, parameter thunks, and scalar `let` bindings iteratively
/// in O(1) stack depth for structural literal inspection during tuple/array type validation.
fn Resolver::unwrap_structural_expr(
  self : Resolver,
  expr : @syntax.Expr,
  ctx : EvalCtx,
  shadow : StaticFrameShadow,
  visited_vars : Array[Int32],
) -> Result[(@syntax.Expr, EvalCtx), SemanticError] {
  let mut cur_u = strip_parens(expr)
  let mut cur_ctx = ctx
  let extra_visited : Array[Int32] = []
  while true {
    match cur_u.kind {
      Ident(parts) => {
        if parts.is_empty() {
          return Ok((cur_u, cur_ctx))
        }
        if parts.length() == 1 {
          let single = parts[0]
          if single == "*" || single == "this" || single == "that" {
            return Ok((cur_u, cur_ctx))
          }
          match cur_ctx.env.lookup(parts) {
            Some(Param(bound)) => {
              match self.step(cur_u.span) {
                Ok(_) => ()
                Err(e) => return Err(e)
              }
              cur_u = strip_parens(bound.expr)
              cur_ctx = {
                env: bound.env,
                active_calls: bound.active_calls,
                active_vars: bound.active_vars,
              }
              continue
            }
            _ => ()
          }
          if shadow.shadows_single(single) {
            return Ok((cur_u, cur_ctx))
          }
        } else if parts[0] == "this" || parts[0] == "that" {
          return Ok((cur_u, cur_ctx))
        }
        match self.resolve_env_lookup(cur_ctx.env, parts, cur_u.span) {
          Ok(Some(User(Var(bid, _, vexpr, Let, venv, _)))) =>
            if visited_vars.contains(bid) || extra_visited.contains(bid) {
              return Ok((cur_u, cur_ctx))
            } else {
              match self.step(cur_u.span) {
                Ok(_) => ()
                Err(e) => return Err(e)
              }
              extra_visited.push(bid)
              cur_u = strip_parens(vexpr)
              cur_ctx = {
                env: venv,
                active_calls: cur_ctx.active_calls,
                active_vars: cur_ctx.active_vars,
              }
              continue
            }
          Ok(_) => return Ok((cur_u, cur_ctx))
          Err(e) => return Err(e)
        }
      }
      _ => return Ok((cur_u, cur_ctx))
    }
  }
  Ok((cur_u, cur_ctx))
}

///|
/// Recursively validate literal tuple fields and array elements against structural
/// `ExpectedParamType` annotations (`{a = int, b = text}`, `[int]`, `[{a = int}]`).
fn Resolver::validate_expr_against_expected(
  self : Resolver,
  fname : String,
  param_label : String,
  raw_ty_label_opt : String?,
  expected : ExpectedParamType,
  expr : @syntax.Expr,
  ctx : EvalCtx,
  shadow : StaticFrameShadow,
) -> Result[Unit, SemanticError] {
  let prefer_func = unwrap_expected_alias(expected) is ExpFunc(_)
  let actual = match
    self.infer_static_expr_type(expr, ctx, shadow, [], prefer_func~) {
    Ok(t) => t
    Err(e) => return Err(e)
  }
  let matches = match self.static_type_matches(expected, actual, expr.span) {
    Ok(m) => m
    Err(e) => return Err(e)
  }
  if !matches {
    let exp_diag = format_expected_type_diag(raw_ty_label_opt, expected)
    return Err(
      SemanticError::new(
        InvalidArgument,
        "function `\{fname}`, \{param_label} expected type \{exp_diag}, but found type `\{actual.as_str()}`",
        expr.span,
      ),
    )
  }
  match unwrap_expected_alias(expected) {
    ExpTuple(Some(expected_fields), has_wc) => {
      let (u, u_ctx) = match
        self.unwrap_structural_expr(expr, ctx, shadow, []) {
        Ok(pair) => pair
        Err(e) => return Err(e)
      }
      match u.kind {
        Tuple(items) => {
          let required_len = expected_fields.length()
          if !has_wc && items.length() != required_len {
            let exp_diag = format_expected_type_diag(raw_ty_label_opt, expected)
            return Err(
              SemanticError::new(
                InvalidArgument,
                "function `\{fname}`, \{param_label} expected type \{exp_diag} with \{required_len} element(s), but found tuple with \{items.length()} element(s)",
                u.span,
              ),
            )
          }
          if has_wc && items.length() < required_len {
            let exp_diag = format_expected_type_diag(raw_ty_label_opt, expected)
            return Err(
              SemanticError::new(
                InvalidArgument,
                "function `\{fname}`, \{param_label} expected type \{exp_diag} with at least \{required_len} element(s), but found tuple with \{items.length()} element(s)",
                u.span,
              ),
            )
          }
          for idx in 0..<required_len {
            let (fname_opt, fty) = expected_fields[idx]
            let val = match strip_parens(items[idx]).kind {
              Assign(_, v) => v
              _ => items[idx]
            }
            let item_label = match fname_opt {
              Some(field_name) => "\{param_label} field `\{field_name}`"
              None => "\{param_label} element \{idx}"
            }
            match
              self.validate_expr_against_expected(
                fname,
                item_label,
                None,
                fty,
                val,
                u_ctx,
                shadow,
              ) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
          }
          Ok(())
        }
        _ => Ok(())
      }
    }
    ExpArray(Some(elem_ty)) => {
      let (u, u_ctx) = match
        self.unwrap_structural_expr(expr, ctx, shadow, []) {
        Ok(pair) => pair
        Err(e) => return Err(e)
      }
      match u.kind {
        Array(items) => {
          for item in items {
            match
              self.validate_expr_against_expected(
                fname,
                "\{param_label} element",
                None,
                elem_ty,
                item,
                u_ctx,
                shadow,
              ) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
          }
          Ok(())
        }
        _ => Ok(())
      }
    }
    _ => Ok(())
  }
}

///|
/// Validate a single annotated function parameter against a resolved `StaticExprType`.
fn Resolver::validate_param_static_type(
  self : Resolver,
  fname : String,
  param : @syntax.FuncParam,
  closure_env : Env,
  actual : StaticExprType,
  arg_span : @syntax.Span,
) -> Result[Unit, SemanticError] {
  match param.ty {
    None => Ok(())
    Some(ty_name) => {
      let expected = match
        self.resolve_param_expected_type(fname, param, ty_name, closure_env) {
        Ok(t) => t
        Err(e) => return Err(e)
      }
      match self.static_type_matches(expected, actual, arg_span) {
        Ok(true) => Ok(())
        Ok(false) => {
          let exp_diag = format_expected_type_diag(Some(ty_name), expected)
          Err(
            SemanticError::new(
              InvalidArgument,
              "function `\{fname}`, param `\{param.name}` expected type \{exp_diag}, but found type `\{actual.as_str()}`",
              arg_span,
            ),
          )
        }
        Err(e) => Err(e)
      }
    }
  }
}

///|
/// Validate a single annotated function parameter against an expression thunk
/// (resolving type annotations in `closure_env` first, and skipping inference when unannotated).
fn Resolver::validate_param_expr_type(
  self : Resolver,
  fname : String,
  param : @syntax.FuncParam,
  closure_env : Env,
  expr : @syntax.Expr,
  ctx : EvalCtx,
  shadow : StaticFrameShadow,
) -> Result[Unit, SemanticError] {
  match param.ty {
    None => Ok(())
    Some(ty_name) => {
      let expected = match
        self.resolve_param_expected_type(fname, param, ty_name, closure_env) {
        Ok(t) => t
        Err(e) => return Err(e)
      }
      self.validate_expr_against_expected(
        fname,
        "param `\{param.name}`",
        Some(ty_name),
        expected,
        expr,
        ctx,
        shadow,
      )
    }
  }
}

///|
/// Validate all annotated positional and named parameters of a user function call.
fn Resolver::validate_func_param_types(
  self : Resolver,
  fname : String,
  pos_params : Array[@syntax.FuncParam],
  pos_args : Array[BoundExpr],
  has_piped_relation : Bool,
  named_params : Array[@syntax.FuncParam],
  provided_named : Map[String, @syntax.Expr],
  caller_ctx : EvalCtx,
  closure_env : Env,
  body_calls : Array[Int32],
  shadow : StaticFrameShadow,
  call_span : @syntax.Span,
) -> Result[Unit, SemanticError] {
  for i in 0..<pos_args.length() {
    let arg = pos_args[i]
    let arg_ctx : EvalCtx = {
      env: arg.env,
      active_calls: arg.active_calls,
      active_vars: arg.active_vars,
    }
    match
      self.validate_param_expr_type(
        fname,
        pos_params[i],
        closure_env,
        arg.expr,
        arg_ctx,
        shadow,
      ) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
  }
  if has_piped_relation {
    let last_param = pos_params[pos_params.length() - 1]
    match
      self.validate_param_static_type(
        fname,
        last_param,
        closure_env,
        TyRelation,
        call_span,
      ) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
  }
  for np in named_params {
    match provided_named.get(np.name) {
      Some(val_expr) =>
        match
          self.validate_param_expr_type(
            fname, np, closure_env, val_expr, caller_ctx, shadow,
          ) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
      None =>
        match np.default_value {
          Some(def_expr) => {
            let def_ctx : EvalCtx = {
              env: closure_env,
              active_calls: body_calls,
              active_vars: caller_ctx.active_vars,
            }
            match
              self.validate_param_expr_type(
                fname, np, closure_env, def_expr, def_ctx, shadow,
              ) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
          }
          None => ()
        }
    }
  }
  Ok(())
}

///|

///|
/// Match `from rel` or `from alias = rel` where `rel` resolves to `CurrentRelation`
/// inside a piped relational user function body.
fn Resolver::match_from_current_relation(
  self : Resolver,
  stage : @syntax.Expr,
  env : Env,
) -> Result[(Bool, String?), SemanticError] {
  let u = strip_parens(stage)
  match u.kind {
    FuncCall(callee, args, named_args) if args.length() == 1 &&
      named_args.is_empty() => {
      let callee_u = strip_parens(callee)
      let is_from = match callee_u.kind {
        Ident(parts) =>
          match self.resolve_env_lookup(env, parts, callee_u.span) {
            Ok(Some(StdTransform("from"))) => true
            Ok(Some(_)) => false
            Ok(None) => lookup_transform_name(parts) == Some("from")
            Err(e) => return Err(e)
          }
        _ => false
      }
      if !is_from {
        return Ok((false, None))
      }
      let arg_u = strip_parens(args[0])
      let (alias_opt, rel_expr) : (String?, @syntax.Expr) = match arg_u.kind {
        Assign(a, rhs) => (Some(a), strip_parens(rhs))
        _ => (None, arg_u)
      }
      match rel_expr.kind {
        Ident(parts) =>
          match env.lookup(parts) {
            Some(CurrentRelation) => Ok((true, alias_opt))
            _ => Ok((false, None))
          }
        _ => Ok((false, None))
      }
    }
    _ => Ok((false, None))
  }
}

///|
/// Build a cloned, re-aliased view of an active `PipelineState` for `from x = rel`
/// inside a piped user function, preserving all CIDs, lineage, sort, partition, and
/// window context without mutating the caller's frame.
fn re_alias_piped_state(
  state : PipelineState,
  new_alias : String,
  span : @syntax.Span,
) -> Result[PipelineState, SemanticError] {
  let cloned_frame = state.frame.clone()
  let mut wildcard_count : Int32 = 0
  for col in cloned_frame.columns {
    if col is All(_, _, _, _) {
      wildcard_count += 1
    }
  }
  if wildcard_count > 1 {
    return Err(
      SemanticError::new(
        InvalidTransform,
        "cannot re-alias a piped relation with multiple open wildcards to `\{new_alias}`",
        span,
        hint="narrow columns with `select { ... }` before re-aliasing the joined relation",
      ),
    )
  }
  for i in 0..<cloned_frame.columns.length() {
    match cloned_frame.columns[i] {
      Single(name, cid, _) =>
        cloned_frame.columns[i] = Single(name, cid, Some(new_alias))
      All(_, tid, tref_id, wc_cid) =>
        cloned_frame.columns[i] = All(Some(new_alias), tid, tref_id, wc_cid)
    }
  }
  for i in 0..<cloned_frame.inputs.length() {
    let inp = cloned_frame.inputs[i]
    cloned_frame.inputs[i] = { ..inp, alias_name: Some(new_alias), }
  }
  Ok({
    transforms: state.transforms,
    frame: cloned_frame,
    in_window: state.in_window,
    sort_mutated_in_window: state.sort_mutated_in_window,
    sql_sort: state.sql_sort,
    window_entry_sql_sort: state.window_entry_sql_sort,
    reset_window_sort_anchor: state.reset_window_sort_anchor,
  })
}

///|
fn Resolver::call_user_func_relation_body(
  self : Resolver,
  bid : Int32,
  fname : String,
  pos_params : Array[@syntax.FuncParam],
  named_params : Array[@syntax.FuncParam],
  return_ty : String?,
  body : @syntax.Expr,
  decl_env : Env,
  bound_env : Env,
  raw_args : Array[@syntax.Expr],
  raw_named : Array[@syntax.NamedArg],
  piped_state : PipelineState?,
  caller_ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[PipelineState, SemanticError] {
  let has_piped = piped_state is Some(_)
  let provided_pos = raw_args.length() + (if has_piped { 1 } else { 0 })
  if provided_pos != pos_params.length() {
    return Err(
      SemanticError::new(
        InvalidArity,
        "function `\{fname}` expects \{pos_params.length()} positional argument(s), got \{provided_pos}",
        span,
      ),
    )
  }
  let child_env = Env::new(Some(bound_env))
  // Bind explicit positional arguments as lazy call-site thunks.
  let bound_pos : Array[BoundExpr] = []
  for i in 0..<raw_args.length() {
    let thunk : BoundExpr = {
      expr: raw_args[i],
      env: caller_ctx.env,
      active_calls: caller_ctx.active_calls,
      active_vars: caller_ctx.active_vars,
    }
    bound_pos.push(thunk)
    child_env.bindings.set(pos_params[i].name, Param(thunk))
  }
  if has_piped {
    child_env.bindings.set(
      pos_params[pos_params.length() - 1].name,
      CurrentRelation,
    )
  }
  // Prepare `body_calls` (including current `bid`) before binding default parameter
  // values so recursive defaults like `let f = x d:(f 1) -> ...` report `RecursionDetected`.
  let body_calls = caller_ctx.active_calls.copy()
  if bid >= 0 {
    body_calls.push(bid)
  }
  // Bind named arguments (validate unknown / duplicate) and fall back to defaults.
  let provided_named : Map[String, @syntax.Expr] = Map([])
  for na in raw_named {
    if provided_named.contains(na.name) {
      return Err(
        SemanticError::new(
          DuplicateNamedArg,
          "duplicate named argument `\{na.name}` in call to `\{fname}`",
          na.span,
        ),
      )
    }
    let mut found = false
    for np in named_params {
      if np.name == na.name {
        found = true
        break
      }
    }
    if !found {
      return Err(
        SemanticError::new(
          UnknownNamedArg,
          "unknown named argument `\{na.name}` in call to `\{fname}`",
          na.span,
        ),
      )
    }
    provided_named.set(na.name, na.value)
  }
  for np in named_params {
    match provided_named.get(np.name) {
      Some(val_expr) => {
        let thunk : BoundExpr = {
          expr: val_expr,
          env: caller_ctx.env,
          active_calls: caller_ctx.active_calls,
          active_vars: caller_ctx.active_vars,
        }
        child_env.bindings.set(np.name, Param(thunk))
      }
      None =>
        match np.default_value {
          Some(def_expr) => {
            let thunk : BoundExpr = {
              expr: def_expr,
              env: decl_env,
              active_calls: body_calls,
              active_vars: caller_ctx.active_vars,
            }
            child_env.bindings.set(np.name, Param(thunk))
          }
          None =>
            return Err(
              SemanticError::new(
                InvalidArgument,
                "missing default value for named parameter `\{np.name}`",
                np.span,
              ),
            )
        }
    }
  }
  let rel_shadow : StaticFrameShadow = match piped_state {
    Some(st) => SingleFrame(st.frame)
    None => NoShadow
  }
  match
    self.validate_func_param_types(
      fname, pos_params, bound_pos, has_piped, named_params, provided_named, caller_ctx,
      decl_env, body_calls, rel_shadow, span,
    ) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let expected_ret = match
    self.validate_func_return_type(fname, return_ty, decl_env, span) {
    Ok(r) => r
    Err(e) => return Err(e)
  }
  if self.policy.strict_return_types {
    match expected_ret {
      Some(exp_r) =>
        match self.static_type_matches(exp_r, TyRelation, span) {
          Ok(true) => ()
          Ok(false) => {
            let exp_diag = format_expected_type_diag(return_ty, exp_r)
            return Err(
              SemanticError::new(
                InvalidArgument,
                "function `\{fname}`, return value expected type \{exp_diag}, but found type `relation`",
                span,
              ),
            )
          }
          Err(e) => return Err(e)
        }
      None => ()
    }
  }
  let body_ctx : EvalCtx = {
    env: child_env,
    active_calls: body_calls,
    active_vars: caller_ctx.active_vars,
  }
  // If `piped_state` is present, body either starts with `CurrentRelation`,
  // `from rel` / `from alias = rel` (where `rel` is `CurrentRelation`),
  // or directly lists transforms to apply onto `piped_state`.
  match piped_state {
    None => self.resolve_pipeline_state(body, body_ctx, None)
    Some(state) => {
      let body_u = strip_parens(body)
      match body_u.kind {
        Pipeline(stages) => {
          if stages.is_empty() {
            return Ok(state)
          }
          let first_u = strip_parens(stages[0])
          let (cur_init, idx0) : (PipelineState, Int32) = match first_u.kind {
            Ident(parts) =>
              match child_env.lookup(parts) {
                Some(CurrentRelation) => (state, 1)
                _ => (state, 0)
              }
            FuncCall(_, _, _) =>
              match self.match_from_current_relation(first_u, child_env) {
                Ok((true, Some(new_alias))) =>
                  match re_alias_piped_state(state, new_alias, first_u.span) {
                    Ok(realiased) => (realiased, 1)
                    Err(e) => return Err(e)
                  }
                Ok((true, None)) => (state, 1)
                Ok((false, _)) => (state, 0)
                Err(e) => return Err(e)
              }
            _ => (state, 0)
          }
          let mut cur = cur_init
          for i in idx0..<stages.length() {
            cur = match self.apply_pipeline_stage(cur, stages[i], body_ctx) {
              Ok(next) => next
              Err(e) => return Err(e)
            }
          }
          Ok(cur)
        }
        Ident(parts) =>
          match child_env.lookup(parts) {
            Some(CurrentRelation) => Ok(state)
            _ => self.apply_pipeline_stage(state, body_u, body_ctx)
          }
        FuncCall(_, _, _) =>
          match self.match_from_current_relation(body_u, child_env) {
            Ok((true, Some(new_alias))) =>
              re_alias_piped_state(state, new_alias, body_u.span)
            Ok((true, None)) => Ok(state)
            Ok((false, _)) => self.apply_pipeline_stage(state, body_u, body_ctx)
            Err(e) => Err(e)
          }
        _ => self.apply_pipeline_stage(state, body_u, body_ctx)
      }
    }
  }
}

///|
/// Resolve a relation argument accepted by `from`, `join`, `append`, `remove`, and `intersect`:
/// - `table` / `schema.table` (external table)
/// - `alias = <relation>`
/// - `let` / `into` cached relation (lazily resolved once; multi-ref sets `prefer_cte = true`)
/// - `(sub-pipeline)`
/// - `[{col = val, ...}, ...]` inline table literal
/// - `s"SELECT ..."` SQL relation
fn Resolver::resolve_relation_arg(
  self : Resolver,
  arg : @syntax.Expr,
  ctx : EvalCtx,
  prefer_cte_subquery : Bool,
) -> Result[(@rq.TableRef, Frame), SemanticError] {
  self.resolve_relation_arg_with_alias(arg, ctx, prefer_cte_subquery, None)
}

///|
fn Resolver::resolve_relation_arg_with_alias(
  self : Resolver,
  arg : @syntax.Expr,
  ctx : EvalCtx,
  prefer_cte_subquery : Bool,
  alias_override : String?,
) -> Result[(@rq.TableRef, Frame), SemanticError] {
  let unwrapped = strip_parens(arg)
  let (inner_alias, target_expr) : (String?, @syntax.Expr) = match
    unwrapped.kind {
    Assign(name, rhs) => (Some(name), strip_parens(rhs))
    _ => (None, unwrapped)
  }
  let alias_name = match alias_override {
    Some(_) => alias_override
    None => inner_alias
  }
  match target_expr.kind {
    Ident(parts) => {
      let resolved = match
        self.resolve_env_lookup(ctx.env, parts, target_expr.span) {
        // A table reference to the active entry resolves to a database table.
        // This also covers sources referenced through another relation binding.
        Ok(Some(User(Var(bid, "main", _, _, _, _)))) if ctx.active_vars.contains(
            bid,
          ) => None
        Ok(other) => other
        Err(e) => return Err(e)
      }
      match resolved {
        Some(User(Var(bid, vname, vexpr, _, venv, vspan))) => {
          if ctx.active_vars.contains(bid) {
            return Err(
              SemanticError::new(
                RecursionDetected,
                "cyclic table reference detected for `\{vname}`",
                target_expr.span,
              ),
            )
          }
          let tid = match self.cached_tables.get(bid) {
            Some(existing_tid) => {
              // Referenced multiple times -> ensure CTE materialization.
              let prev = self.tables[existing_tid]
              self.tables[existing_tid] = {
                id: prev.id,
                name: prev.name,
                relation: prev.relation,
                prefer_cte: true,
              }
              existing_tid
            }
            None => {
              let next_vars = ctx.active_vars.copy()
              next_vars.push(bid)
              let var_ctx : EvalCtx = {
                env: venv,
                active_calls: ctx.active_calls,
                active_vars: next_vars,
              }
              let rel = match self.resolve_relation_expr(vexpr, var_ctx) {
                Ok(r) => r
                Err(e) => return Err(e)
              }
              let new_tid = match
                self.register_table(Some(vname), rel, true, vspan) {
                Ok(t) => t
                Err(e) => return Err(e)
              }
              self.cached_tables.set(bid, new_tid)
              new_tid
            }
          }
          self.instantiate_table_ref(tid, alias_name, target_expr.span)
        }
        Some(User(Param(bound))) => {
          match self.step(target_expr.span) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
          let bound_ctx : EvalCtx = {
            env: bound.env,
            active_calls: bound.active_calls,
            active_vars: bound.active_vars,
          }
          self.resolve_relation_arg_with_alias(
            bound.expr,
            bound_ctx,
            prefer_cte_subquery,
            alias_name,
          )
        }
        Some(User(Func(_, _, _, _, _, _, _))) =>
          Err(
            SemanticError::new(
              InvalidArgument,
              "function `\{join_parts(parts)}` cannot be used directly as a table without arguments",
              target_expr.span,
            ),
          )
        Some(User(CurrentRelation)) =>
          Err(
            SemanticError::new(
              InvalidTransform,
              "current relation cannot be used inside `from`",
              target_expr.span,
            ),
          )
        Some(User(TypeDef(_, _, _, _, _))) | Some(StdType(_)) =>
          Err(
            SemanticError::new(
              InvalidArgument,
              "type `\{join_parts(parts)}` cannot be used as a table",
              target_expr.span,
            ),
          )
        Some(Module(_)) | Some(StdModule(_)) =>
          Err(
            SemanticError::new(
              InvalidArgument,
              "module `\{join_parts(parts)}` cannot be used as a table",
              target_expr.span,
            ),
          )
        Some(StdBuiltin(_))
        | Some(StdTransform(_))
        | Some(StdCast)
        | Some(User(Import(_, _, _, _))) =>
          Err(
            SemanticError::new(
              InvalidArgument,
              "`\{join_parts(parts)}` cannot be used as a table",
              target_expr.span,
            ),
          )
        None => {
          if parts.is_empty() || parts.contains("*") {
            return Err(
              SemanticError::new(
                InvalidArgument,
                "invalid table name `\{join_parts(parts)}`",
                target_expr.span,
              ),
            )
          }
          let tid = match
            self.get_or_create_extern_table(parts, target_expr.span) {
            Ok(t) => t
            Err(e) => return Err(e)
          }
          self.instantiate_table_ref(tid, alias_name, target_expr.span)
        }
      }
    }
    Array(rows) => {
      let rel = match self.resolve_inline_table(rows, ctx, target_expr.span) {
        Ok(r) => r
        Err(e) => return Err(e)
      }
      let tid = match
        self.register_table(
          alias_name,
          rel,
          prefer_cte_subquery,
          target_expr.span,
        ) {
        Ok(t) => t
        Err(e) => return Err(e)
      }
      self.instantiate_table_ref(tid, alias_name, target_expr.span)
    }
    SString(items) => {
      let parts = match
        self.lower_interp_items(
          items,
          Frame::empty(),
          [],
          PureScalar,
          ctx,
          false,
        ) {
        Ok(p) => p
        Err(e) => return Err(e)
      }
      let rel : @rq.Relation = {
        kind: SString(parts),
        columns: [Wildcard],
        span: target_expr.span,
      }
      let tid = match
        self.register_table(
          alias_name,
          rel,
          prefer_cte_subquery,
          target_expr.span,
        ) {
        Ok(t) => t
        Err(e) => return Err(e)
      }
      self.instantiate_table_ref(tid, alias_name, target_expr.span)
    }
    Pipeline(st) => {
      if st.length() == 2 {
        match self.match_piped_from_text_stage(st[0], st[1], ctx) {
          Ok(Some((named_args, ft_span))) => {
            let rel = match
              self.resolve_from_text([st[0]], named_args, ctx, ft_span) {
              Ok(r) => r
              Err(e) => return Err(e)
            }
            let tid = match
              self.register_table(
                alias_name,
                rel,
                prefer_cte_subquery,
                target_expr.span,
              ) {
              Ok(t) => t
              Err(e) => return Err(e)
            }
            return self.instantiate_table_ref(tid, alias_name, target_expr.span)
          }
          Ok(None) =>
            match self.match_piped_read_file_stage(st[0], st[1], ctx) {
              Ok(Some((tr_name, named_args, rf_span))) => {
                let rel = match
                  self.resolve_read_file(
                    tr_name,
                    [st[0]],
                    named_args,
                    ctx,
                    rf_span,
                  ) {
                  Ok(r) => r
                  Err(e) => return Err(e)
                }
                let tid = match
                  self.register_table(alias_name, rel, true, target_expr.span) {
                  Ok(t) => t
                  Err(e) => return Err(e)
                }
                return self.instantiate_table_ref(
                  tid,
                  alias_name,
                  target_expr.span,
                )
              }
              Ok(None) => ()
              Err(e) => return Err(e)
            }
          Err(e) => return Err(e)
        }
      }
      let rel = match self.resolve_relation_expr(target_expr, ctx) {
        Ok(r) => r
        Err(e) => return Err(e)
      }
      let tid = match
        self.register_table(alias_name, rel, true, target_expr.span) {
        Ok(t) => t
        Err(e) => return Err(e)
      }
      self.instantiate_table_ref(tid, alias_name, target_expr.span)
    }
    FuncCall(callee, args, named_args) => {
      let callee_u = strip_parens(callee)
      let direct_rel_tr : String? = match callee_u.kind {
        Ident(parts) =>
          match self.resolve_env_lookup(ctx.env, parts, callee_u.span) {
            Ok(
              Some(
                StdTransform(
                  "from_text"
                  | "read_csv"
                  | "read_parquet"
                  | "read_json" as tr,
                ),
              ),
            ) => Some(tr)
            Ok(Some(_)) => None
            Ok(None) =>
              match lookup_transform_name(parts) {
                Some(
                  "from_text"
                  | "read_csv"
                  | "read_parquet"
                  | "read_json" as tr,
                ) => Some(tr)
                _ => None
              }
            Err(e) => return Err(e)
          }
        _ => None
      }
      match direct_rel_tr {
        Some("from_text") => {
          let rel = match
            self.resolve_from_text(args, named_args, ctx, target_expr.span) {
            Ok(r) => r
            Err(e) => return Err(e)
          }
          let tid = match
            self.register_table(
              alias_name,
              rel,
              prefer_cte_subquery,
              target_expr.span,
            ) {
            Ok(t) => t
            Err(e) => return Err(e)
          }
          return self.instantiate_table_ref(tid, alias_name, target_expr.span)
        }
        Some(tr_name) => {
          let rel = match
            self.resolve_read_file(
              tr_name,
              args,
              named_args,
              ctx,
              target_expr.span,
            ) {
            Ok(r) => r
            Err(e) => return Err(e)
          }
          let tid = match
            self.register_table(alias_name, rel, true, target_expr.span) {
            Ok(t) => t
            Err(e) => return Err(e)
          }
          return self.instantiate_table_ref(tid, alias_name, target_expr.span)
        }
        None => ()
      }
      let rel = match self.resolve_relation_expr(target_expr, ctx) {
        Ok(r) => r
        Err(e) => return Err(e)
      }
      let tid = match
        self.register_table(alias_name, rel, true, target_expr.span) {
        Ok(t) => t
        Err(e) => return Err(e)
      }
      self.instantiate_table_ref(tid, alias_name, target_expr.span)
    }
    _ =>
      Err(
        SemanticError::new(
          InvalidArgument,
          "expected a table name, inline table literal `[{...}]`, s-string, or subquery",
          target_expr.span,
        ),
      )
  }
}

///|
/// Validate and lower an inline table literal `[{col = expr, ...}, ...]`.
fn Resolver::resolve_inline_table(
  self : Resolver,
  rows : Array[@syntax.Expr],
  ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[@rq.Relation, SemanticError] {
  if rows.is_empty() {
    return Err(
      SemanticError::new(
        InvalidInlineTable,
        "inline table literal cannot be empty",
        span,
        hint="provide at least one row such as `[{id = 1}]`",
      ),
    )
  }
  let col_names : Array[String] = []
  let col_index : Map[String, Int32] = Map([])
  let lowered_rows : Array[Array[@rq.Expr]] = []
  let empty_frame = Frame::empty()
  let dummy_transforms : Array[@rq.Transform] = []
  for row_idx in 0..<rows.length() {
    let row_expr = strip_parens(rows[row_idx])
    let items = match row_expr.kind {
      Tuple(it) => it
      _ =>
        return Err(
          SemanticError::new(
            InvalidInlineTable,
            "inline table row must be a record tuple `{col = value, ...}`",
            row_expr.span,
          ),
        )
    }
    if items.is_empty() {
      return Err(
        SemanticError::new(
          InvalidInlineTable,
          "inline table row cannot be empty `{}`",
          row_expr.span,
        ),
      )
    }
    if row_idx == 0 {
      let row_vals : Array[@rq.Expr] = []
      for item in items {
        match strip_parens(item).kind {
          Assign(col_name, val_expr) => {
            if col_index.contains(col_name) {
              return Err(
                SemanticError::new(
                  DuplicateColumn,
                  "duplicate column `\{col_name}` in inline table row",
                  item.span,
                ),
              )
            }
            let idx : Int32 = col_names.length()
            col_names.push(col_name)
            col_index.set(col_name, idx)
            let lowered = match
              self.lower_expr(
                val_expr,
                empty_frame,
                dummy_transforms,
                PureScalar,
                ctx,
              ) {
              Ok(l) => l
              Err(e) => return Err(e)
            }
            row_vals.push(lowered.expr)
          }
          _ =>
            return Err(
              SemanticError::new(
                InvalidInlineTable,
                "inline table fields must be named assignments `col = value`",
                item.span,
              ),
            )
        }
      }
      lowered_rows.push(row_vals)
    } else {
      if items.length() != col_names.length() {
        return Err(
          SemanticError::new(
            InvalidInlineTable,
            "inline table row \{row_idx + 1} has \{items.length()} column(s), expected \{col_names.length()}",
            row_expr.span,
          ),
        )
      }
      let row_map : Map[String, @rq.Expr] = Map([])
      for item in items {
        match strip_parens(item).kind {
          Assign(col_name, val_expr) => {
            if !col_index.contains(col_name) {
              return Err(
                SemanticError::new(
                  InvalidInlineTable,
                  "unexpected column `\{col_name}` in inline table row \{row_idx + 1}",
                  item.span,
                ),
              )
            }
            if row_map.contains(col_name) {
              return Err(
                SemanticError::new(
                  DuplicateColumn,
                  "duplicate column `\{col_name}` in inline table row \{row_idx + 1}",
                  item.span,
                ),
              )
            }
            let lowered = match
              self.lower_expr(
                val_expr,
                empty_frame,
                dummy_transforms,
                PureScalar,
                ctx,
              ) {
              Ok(l) => l
              Err(e) => return Err(e)
            }
            row_map.set(col_name, lowered.expr)
          }
          _ =>
            return Err(
              SemanticError::new(
                InvalidInlineTable,
                "inline table fields must be named assignments `col = value`",
                item.span,
              ),
            )
        }
      }
      let ordered : Array[@rq.Expr] = []
      for cname in col_names {
        match row_map.get(cname) {
          Some(v) => ordered.push(v)
          None =>
            return Err(
              SemanticError::new(
                InvalidInlineTable,
                "missing column `\{cname}` in inline table row \{row_idx + 1}",
                row_expr.span,
              ),
            )
        }
      }
      lowered_rows.push(ordered)
    }
  }
  let rel_cols : Array[@rq.RelationColumn] = []
  for cname in col_names {
    rel_cols.push(Single(Some(cname)))
  }
  Ok({ kind: Literal(col_names, lowered_rows), columns: rel_cols, span, })
}

///|
/// Recursively unwrap `Paren` wrappers and expand `Param(BoundExpr)` thunks so
/// structural transform arguments (`Tuple`, `Assign`, `Unary(Neg|Pos|Not)`, etc.)
/// passed through custom function parameters preserve both syntax and lexical scope.
fn Resolver::unwrap_syntax_arg(
  self : Resolver,
  expr : @syntax.Expr,
  ctx : EvalCtx,
) -> Result[(@syntax.Expr, EvalCtx), SemanticError] {
  let mut cur = strip_parens(expr)
  let mut cur_ctx = ctx
  while true {
    match cur.kind {
      Ident([single]) =>
        match cur_ctx.env.lookup([single]) {
          Some(Param(bound)) => {
            match self.step(cur.span) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
            cur = strip_parens(bound.expr)
            cur_ctx = {
              env: bound.env,
              active_calls: bound.active_calls,
              active_vars: bound.active_vars,
            }
          }
          _ => break
        }
      _ => break
    }
  }
  Ok((cur, cur_ctx))
}

///|
fn Resolver::extract_items_with_ctx(
  self : Resolver,
  arg : @syntax.Expr,
  ctx : EvalCtx,
) -> Result[Array[(@syntax.Expr, EvalCtx)], SemanticError] {
  let (u, u_ctx) = match self.unwrap_syntax_arg(arg, ctx) {
    Ok(pair) => pair
    Err(e) => return Err(e)
  }
  match u.kind {
    Tuple(items) => {
      let out : Array[(@syntax.Expr, EvalCtx)] = []
      for it in items {
        let pair = match self.unwrap_syntax_arg(it, u_ctx) {
          Ok(p) => p
          Err(e) => return Err(e)
        }
        out.push(pair)
      }
      Ok(out)
    }
    _ => Ok([(u, u_ctx)])
  }
}

///|
fn reject_named_args(
  transform_name : String,
  named_args : Array[@syntax.NamedArg],
) -> Result[Unit, SemanticError] {
  if !named_args.is_empty() {
    return Err(
      SemanticError::new(
        UnknownNamedArg,
        "`\{transform_name}` does not accept named argument `\{named_args[0].name}`",
        named_args[0].span,
      ),
    )
  }
  Ok(())
}

///|
/// `filter <cond>`
fn Resolver::apply_filter(
  self : Resolver,
  state : PipelineState,
  args : Array[@syntax.Expr],
  named_args : Array[@syntax.NamedArg],
  ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[PipelineState, SemanticError] {
  match reject_named_args("filter", named_args) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  if args.length() != 1 {
    return Err(
      SemanticError::new(
        InvalidArity,
        "`filter` expects 1 argument, got \{args.length()}",
        span,
      ),
    )
  }
  let lowered = match
    self.lower_expr(
      args[0],
      state.frame,
      state.transforms,
      Row(true, false),
      ctx,
    ) {
    Ok(l) => l
    Err(e) => return Err(e)
  }
  state.transforms.push(Filter(lowered.expr))
  Ok(state)
}

///|
/// Look up a previously resolved wildcard column without creating a new cid.
fn Resolver::lookup_materialized_wildcard_column(
  self : Resolver,
  tref : Int32,
  wc_cid : Int32,
  name : String,
) -> Int32? {
  let cache = match self.wildcard_origins.get(wc_cid) {
    Some(Table(_, origin_tref)) => self.tref_col_cache.get(origin_tref)
    Some(SetOpWildcard(_, _, _) | LoopWildcard(_, _, _)) =>
      self.wildcard_col_cache.get(wc_cid)
    None => self.tref_col_cache.get(tref)
  }
  match cache {
    Some(cols) => cols.get(name)
    None => None
  }
}

///|
fn Resolver::lookup_derive_input(
  self : Resolver,
  frame : Frame,
  name : String,
  lookup : FrameLookup,
) -> FrameLookup {
  // Compare the explicit input with wildcard columns discovered in this tuple.
  // A tuple alias can be replaced by the discovered input for scalar lookup.
  guard self.derive_wildcard_refs is Some(refs) &&
    lookup is FoundSingle(cid, _, _) else {
    return lookup
  }
  let input_cid = self.open_group_keys.get(cid).unwrap_or(cid)
  let mut found : FrameLookup = if self.columns[input_cid].origin
    is Computed(_, _) {
    NotFound
  } else {
    lookup
  }
  for col in frame.columns {
    if col is All(table_alias, _, tref, wc) &&
      self.lookup_materialized_wildcard_column(tref, wc, name) is Some(input) &&
      refs.contains(input) {
      if found is FoundSingle(previous, _, _) &&
        self.open_group_keys.get(previous).unwrap_or(previous) != input {
        return Ambiguous(
          "column `\{name}` is ambiguous; qualify it with a table alias",
        )
      }
      found = FoundSingle(input, Some(name), table_alias)
    }
  }
  if found is NotFound {
    lookup
  } else {
    found
  }
}

///|
/// `derive { a = ..., b = a + 1 }`
/// Updates `Frame` from left to right, replacing matching `Single` columns
/// in-place and adding `Single` entries to shadow `All` wildcards.
///
/// Later items see columns introduced earlier in the same `derive` (and
/// redefinitions of previously computed columns), but a redefinition of a
/// relation-sourced input column does not hide that input from the rest of the
/// tuple. For open inputs, resolving a wildcard column (including `t.x`)
/// also makes that input visible to later items in the tuple. A fresh
/// `derive` starts with the output frame of the preceding stage.
fn Resolver::apply_derive(
  self : Resolver,
  state : PipelineState,
  args : Array[@syntax.Expr],
  named_args : Array[@syntax.NamedArg],
  ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[PipelineState, SemanticError] {
  match reject_named_args("derive", named_args) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  if args.length() != 1 {
    return Err(
      SemanticError::new(
        InvalidArity,
        "`derive` expects 1 argument, got \{args.length()}",
        span,
      ),
    )
  }
  let items = match self.extract_items_with_ctx(args[0], ctx) {
    Ok(it) => it
    Err(e) => return Err(e)
  }
  if items.is_empty() {
    return Err(
      SemanticError::new(
        InvalidArgument,
        "`derive` requires at least one column expression",
        args[0].span,
      ),
    )
  }
  // Frame used to evaluate the tuple items: it keeps relation-sourced input
  // columns visible even after an item redefines their name.
  let eval_frame = state.frame.clone()
  let wildcard_refs : Map[Int32, Bool] = Map([])
  let seen_derive_aliases : Map[String, Bool] = Map([])
  for pair in items {
    let (item_u, item_ctx) = pair
    let (col_name, rhs) : (String?, @syntax.Expr) = match item_u.kind {
      Assign(name, val) => (Some(name), val)
      _ => (None, item_u)
    }
    if self.policy.strict_duplicate_aliases {
      match col_name {
        Some(n) => {
          if seen_derive_aliases.contains(n) {
            return Err(
              SemanticError::new(
                DuplicateColumn,
                "duplicate column alias `\{n}` in `derive`",
                item_u.span,
              ),
            )
          }
          seen_derive_aliases.set(n, true)
        }
        None => ()
      }
    }
    let saved_refs = self.derive_wildcard_refs
    self.derive_wildcard_refs = Some(wildcard_refs)
    let result = self.lower_expr(
      rhs,
      eval_frame,
      state.transforms,
      Row(true, true),
      item_ctx,
    )
    self.derive_wildcard_refs = saved_refs
    let lowered = match result {
      Ok(l) => l
      Err(e) => return Err(e)
    }
    let compute_kind : @rq.ComputeKind = match lowered.atomic_window {
      Some(_) => Windowed
      None => Derived
    }
    let cid = match
      self.alloc_column(
        col_name,
        Computed(lowered.expr, compute_kind),
        item_u.span,
      ) {
      Ok(c) => c
      Err(e) => return Err(e)
    }
    state.transforms.push(
      Compute({
        id: cid,
        expr: lowered.expr,
        window: lowered.atomic_window,
        is_aggregation: false,
        name: col_name,
        span: item_u.span,
      }),
    )
    let keep_input_visible = match col_name {
      Some(name) =>
        match eval_frame.lookup_unqualified(name) {
          FoundSingle(old_cid, _, _) =>
            self.open_group_keys.contains(old_cid) ||
            !(self.columns[old_cid].origin is Computed(_, _))
          FoundWildcard(_, tref, wc_cid, _) =>
            match self.lookup_materialized_wildcard_column(tref, wc_cid, name) {
              Some(old_cid) => wildcard_refs.contains(old_cid)
              None => false
            }
          NotFound | Ambiguous(_) => false
        }
      None => false
    }
    if !keep_input_visible {
      eval_frame.upsert_derived(col_name, cid)
    }
    state.frame.upsert_derived(col_name, cid)
  }
  Ok(state)
}

///|
/// Demote earlier conflicting `Single` entries in `new_cols` to anonymous (`None`)
/// when a later `select` item introduces `new_name` with `new_tbl_alias`.
/// Conflicts occur when `old_name == new_name` and either table alias is `None` or
/// both table aliases match (preserving distinct multi-table qualified selections
/// such as `select { e.name, d.name }`).
fn Resolver::demote_conflicting_select_cols(
  self : Resolver,
  new_cols : Array[FrameColumn],
  local_computes : Map[Int32, Int32],
  transforms : Array[@rq.Transform],
  new_name : String,
  new_tbl_alias : String?,
  skip_cid : Int32?,
  span : @syntax.Span,
) -> Result[Unit, SemanticError] {
  for i in 0..<new_cols.length() {
    match new_cols[i] {
      Single(Some(old_name), old_cid, old_tbl_alias) if old_name == new_name &&
        skip_cid != Some(old_cid) &&
        (
          old_tbl_alias == new_tbl_alias ||
          old_tbl_alias is None ||
          new_tbl_alias is None
        ) => {
        if self.policy.strict_duplicate_aliases {
          return Err(
            SemanticError::new(
              DuplicateColumn,
              "duplicate column name `\{new_name}` in `select`",
              span,
            ),
          )
        }
        match local_computes.get(old_cid) {
          Some(tr_idx) => {
            match transforms[tr_idx] {
              Compute(c) => transforms[tr_idx] = Compute({ ..c, name: None, })
              _ => ()
            }
            let prev_meta = self.columns[old_cid]
            self.columns[old_cid] = { ..prev_meta, name: None, }
            new_cols[i] = Single(None, old_cid, None)
          }
          None => {
            let anon_expr : @rq.Expr = { kind: ColumnRef(old_cid), span, }
            let anon_cid = match
              self.alloc_column(None, Computed(anon_expr, Derived), span) {
              Ok(c) => c
              Err(e) => return Err(e)
            }
            let tr_idx = transforms.length()
            transforms.push(
              Compute({
                id: anon_cid,
                expr: anon_expr,
                window: None,
                is_aggregation: false,
                name: None,
                span,
              }),
            )
            local_computes.set(anon_cid, tr_idx)
            new_cols[i] = Single(None, anon_cid, None)
          }
        }
      }
      _ => ()
    }
  }
  Ok(())
}

///|
/// `select { ... }`, `select col`, `select *`, `select alias.*`, and `select !{ ... }`.
fn Resolver::apply_select(
  self : Resolver,
  state : PipelineState,
  args : Array[@syntax.Expr],
  named_args : Array[@syntax.NamedArg],
  ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[PipelineState, SemanticError] {
  match reject_named_args("select", named_args) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  if args.length() != 1 {
    return Err(
      SemanticError::new(
        InvalidArity,
        "`select` expects 1 argument, got \{args.length()}",
        span,
      ),
    )
  }
  let (arg_u, arg_ctx) = match self.unwrap_syntax_arg(args[0], ctx) {
    Ok(pair) => pair
    Err(e) => return Err(e)
  }
  // Exclusion form: `select !{a, b}` or `select !a`
  match arg_u.kind {
    Unary(Not, inner) =>
      return self.apply_select_exclude(state, inner, arg_ctx, span)
    _ => ()
  }
  let items = match self.extract_items_with_ctx(arg_u, arg_ctx) {
    Ok(it) => it
    Err(e) => return Err(e)
  }
  if items.is_empty() {
    return Err(
      SemanticError::new(
        InvalidArgument,
        "`select` requires at least one column",
        arg_u.span,
      ),
    )
  }
  let input_frame = state.frame
  let new_cols : Array[FrameColumn] = []
  let local_computes : Map[Int32, Int32] = Map([])
  for pair in items {
    let (item_u, item_ctx) = pair
    match item_u.kind {
      Ident(["*"]) | Ident(["this", "*"]) =>
        for fc in input_frame.columns {
          match self.step(item_u.span) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
          match fc {
            Single(Some(col_name), cid, tbl_alias) =>
              match
                self.demote_conflicting_select_cols(
                  new_cols,
                  local_computes,
                  state.transforms,
                  col_name,
                  tbl_alias,
                  Some(cid),
                  item_u.span,
                ) {
                Ok(_) => ()
                Err(e) => return Err(e)
              }
            _ => ()
          }
          new_cols.push(fc)
        }
      Ident([alias_name, "*"]) => {
        let matched = input_frame.columns_for_alias(alias_name)
        if matched.is_empty() {
          return Err(
            SemanticError::new(
              UndefinedIdent,
              "unknown table alias `\{alias_name}` in `\{alias_name}.*`",
              item_u.span,
            ),
          )
        }
        for fc in matched {
          match self.step(item_u.span) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
          match fc {
            Single(Some(col_name), cid, tbl_alias) =>
              match
                self.demote_conflicting_select_cols(
                  new_cols,
                  local_computes,
                  state.transforms,
                  col_name,
                  tbl_alias,
                  Some(cid),
                  item_u.span,
                ) {
                Ok(_) => ()
                Err(e) => return Err(e)
              }
            _ => ()
          }
          new_cols.push(fc)
        }
      }
      Assign(alias_name, rhs) => {
        let lowered = match
          self.lower_expr(
            rhs,
            input_frame,
            state.transforms,
            Row(true, true),
            item_ctx,
          ) {
          Ok(l) => l
          Err(e) => return Err(e)
        }
        match
          self.demote_conflicting_select_cols(
            new_cols,
            local_computes,
            state.transforms,
            alias_name,
            None,
            None,
            item_u.span,
          ) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
        let compute_kind : @rq.ComputeKind = match lowered.atomic_window {
          Some(_) => Windowed
          None => Derived
        }
        let cid = match
          self.alloc_column(
            Some(alias_name),
            Computed(lowered.expr, compute_kind),
            item_u.span,
          ) {
          Ok(c) => c
          Err(e) => return Err(e)
        }
        let tr_idx = state.transforms.length()
        state.transforms.push(
          Compute({
            id: cid,
            expr: lowered.expr,
            window: lowered.atomic_window,
            is_aggregation: false,
            name: Some(alias_name),
            span: item_u.span,
          }),
        )
        local_computes.set(cid, tr_idx)
        new_cols.push(Single(Some(alias_name), cid, None))
      }
      Ident(parts) => {
        // Direct column selection preserves its existing `cid`, name, and table alias
        // unless it expands a scalar `let` or function parameter into a computed expr.
        let lowered = match
          self.lower_expr(
            item_u,
            input_frame,
            state.transforms,
            Row(true, true),
            item_ctx,
          ) {
          Ok(l) => l
          Err(e) => return Err(e)
        }
        match lowered.expr.kind {
          ColumnRef(cid) => {
            // Same-source dedup for unaliased `Ident` resolving directly to an
            // already-selected `cid` (e.g. `select {id, id}`, `select {e.id, id}`).
            let mut already_selected = false
            for existing in new_cols {
              match existing {
                Single(_, existing_cid, _) if existing_cid == cid => {
                  already_selected = true
                  break
                }
                _ => ()
              }
            }
            if already_selected {
              if self.policy.strict_duplicate_aliases {
                let dup_label = match self.columns[cid].name {
                  Some(n) => n
                  None => join_parts(parts)
                }
                return Err(
                  SemanticError::new(
                    DuplicateColumn,
                    "duplicate column name `\{dup_label}` in `select`",
                    item_u.span,
                  ),
                )
              }
              continue
            }
            let meta = self.columns[cid]
            let col_name = meta.name
            let is_explicit_qual = parts.length() == 2 && parts[0] != "this"
            let tbl_alias : String? = if is_explicit_qual {
              Some(parts[0])
            } else {
              let (_, a) = input_frame.lookup_cid_info(cid)
              match a {
                Some(_) => a
                None =>
                  match meta.origin {
                    TableColumn(_, tr_id, _) | TableWildcard(_, tr_id) => {
                      let mut found_alias : String? = None
                      for inp in input_frame.inputs {
                        if inp.table_ref_id == tr_id {
                          found_alias = inp.alias_name
                          break
                        }
                      }
                      found_alias
                    }
                    _ => None
                  }
              }
            }
            match col_name {
              Some(n) =>
                match
                  self.demote_conflicting_select_cols(
                    new_cols,
                    local_computes,
                    state.transforms,
                    n,
                    tbl_alias,
                    None,
                    item_u.span,
                  ) {
                  Ok(_) => ()
                  Err(e) => return Err(e)
                }
              None => ()
            }
            new_cols.push(Single(col_name, cid, tbl_alias))
          }
          _ => {
            let inferred_name = if parts.length() == 1 {
              Some(parts[0])
            } else {
              None
            }
            match inferred_name {
              Some(n) =>
                match
                  self.demote_conflicting_select_cols(
                    new_cols,
                    local_computes,
                    state.transforms,
                    n,
                    None,
                    None,
                    item_u.span,
                  ) {
                  Ok(_) => ()
                  Err(e) => return Err(e)
                }
              None => ()
            }
            let compute_kind : @rq.ComputeKind = match lowered.atomic_window {
              Some(_) => Windowed
              None => Derived
            }
            let cid = match
              self.alloc_column(
                inferred_name,
                Computed(lowered.expr, compute_kind),
                item_u.span,
              ) {
              Ok(c) => c
              Err(e) => return Err(e)
            }
            let tr_idx = state.transforms.length()
            state.transforms.push(
              Compute({
                id: cid,
                expr: lowered.expr,
                window: lowered.atomic_window,
                is_aggregation: false,
                name: inferred_name,
                span: item_u.span,
              }),
            )
            local_computes.set(cid, tr_idx)
            new_cols.push(Single(inferred_name, cid, None))
          }
        }
      }
      _ => {
        let lowered = match
          self.lower_expr(
            item_u,
            input_frame,
            state.transforms,
            Row(true, true),
            item_ctx,
          ) {
          Ok(l) => l
          Err(e) => return Err(e)
        }
        let compute_kind : @rq.ComputeKind = match lowered.atomic_window {
          Some(_) => Windowed
          None => Derived
        }
        let cid = match
          self.alloc_column(
            None,
            Computed(lowered.expr, compute_kind),
            item_u.span,
          ) {
          Ok(c) => c
          Err(e) => return Err(e)
        }
        let tr_idx = state.transforms.length()
        state.transforms.push(
          Compute({
            id: cid,
            expr: lowered.expr,
            window: lowered.atomic_window,
            is_aggregation: false,
            name: None,
            span: item_u.span,
          }),
        )
        local_computes.set(cid, tr_idx)
        new_cols.push(Single(None, cid, None))
      }
    }
  }
  if new_cols.is_empty() {
    return Err(
      SemanticError::new(
        InvalidArgument,
        "`select` produced an empty column frame",
        span,
      ),
    )
  }
  state.frame = {
    columns: new_cols,
    inputs: input_frame.inputs,
    sort: input_frame.sort,
    partition: input_frame.partition,
    window_frame: input_frame.window_frame,
  }
  Ok(state)
}

///|
/// `select !{...}` exclusion logic:
/// - Removes explicit `Single` columns and `alias.*` wildcards.
/// - Errors with `InvalidArgument` if trying to exclude a column only present
///   inside an unknown-schema `All` wildcard, or if the resulting frame is empty.
fn Resolver::apply_select_exclude(
  self : Resolver,
  state : PipelineState,
  target : @syntax.Expr,
  ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[PipelineState, SemanticError] {
  let items = match self.extract_items_with_ctx(target, ctx) {
    Ok(it) => it
    Err(e) => return Err(e)
  }
  if items.is_empty() {
    return Err(
      SemanticError::new(
        InvalidArgument,
        "`select !{...}` requires at least one column to exclude",
        target.span,
      ),
    )
  }
  let next_frame = state.frame.clone()
  for pair in items {
    let (item_u, _) = pair
    let res : ExcludeResult = match item_u.kind {
      Ident(["*"]) | Ident(["this", "*"]) =>
        return Err(
          SemanticError::new(
            InvalidArgument,
            "cannot exclude `*` as it would leave an empty column frame",
            item_u.span,
          ),
        )
      Ident([alias_name, "*"]) => next_frame.exclude_alias_wildcard(alias_name)
      Ident(["this", col_name]) => next_frame.exclude_unqualified(col_name)
      Ident([alias_name, col_name]) =>
        next_frame.exclude_qualified(alias_name, col_name)
      Ident([col_name]) => next_frame.exclude_unqualified(col_name)
      _ =>
        return Err(
          SemanticError::new(
            InvalidArgument,
            "expected column name or `alias.*` inside `select !{...}`",
            item_u.span,
          ),
        )
    }
    match res {
      Removed => ()
      UnknownWildcardColumn(name) =>
        return Err(
          SemanticError::new(
            InvalidArgument,
            "cannot exclude column `\{name}` from a table with unknown schema `*`",
            item_u.span,
            hint="explicitly select known columns before excluding, or exclude the whole wildcard with `!{alias.*}`",
          ),
        )
      NotFound(name) =>
        return Err(
          SemanticError::new(
            UndefinedIdent,
            "column `\{name}` not found in current frame for `select !{...}`",
            item_u.span,
          ),
        )
      Ambiguous(msg) =>
        return Err(SemanticError::new(AmbiguousColumn, msg, item_u.span))
    }
  }
  if next_frame.columns.is_empty() {
    return Err(
      SemanticError::new(
        InvalidArgument,
        "`select !{...}` excluded all columns, leaving an empty column frame",
        span,
      ),
    )
  }
  state.frame = next_frame
  Ok(state)
}

///|
/// Parse sort keys (materializing complex expressions as anonymous `Compute`
/// without adding them to `Frame.columns`).
fn Resolver::resolve_sort_keys(
  self : Resolver,
  arg : @syntax.Expr,
  frame : Frame,
  transforms : Array[@rq.Transform],
  ctx : EvalCtx,
) -> Result[Array[@rq.ColumnSort], SemanticError] {
  let items = match self.extract_items_with_ctx(arg, ctx) {
    Ok(it) => it
    Err(e) => return Err(e)
  }
  if items.is_empty() {
    return Err(
      SemanticError::new(
        InvalidArgument,
        "`sort` requires at least one sort key",
        arg.span,
      ),
    )
  }
  let sorts : Array[@rq.ColumnSort] = []
  for pair in items {
    let (item_u, item_ctx) = pair
    let (direction, key_expr) : (@rq.SortDirection, @syntax.Expr) = match
      item_u.kind {
      Unary(Neg, inner) => (Desc, strip_parens(inner))
      Unary(Pos, inner) => (Asc, strip_parens(inner))
      Assign(_, _) =>
        return Err(
          SemanticError::new(
            InvalidArgument,
            "column assignment `=` is not allowed inside `sort`",
            item_u.span,
          ),
        )
      _ => (Asc, item_u)
    }
    let lowered = match
      self.lower_expr(key_expr, frame, transforms, Row(true, true), item_ctx) {
      Ok(l) => l
      Err(e) => return Err(e)
    }
    let cid = match (lowered.expr.kind, lowered.atomic_window) {
      (ColumnRef(existing_cid), None) => existing_cid
      _ => {
        let compute_kind : @rq.ComputeKind = match lowered.atomic_window {
          Some(_) => Windowed
          None => Derived
        }
        let new_cid = match
          self.alloc_column(
            None,
            Computed(lowered.expr, compute_kind),
            key_expr.span,
          ) {
          Ok(c) => c
          Err(e) => return Err(e)
        }
        transforms.push(
          Compute({
            id: new_cid,
            expr: lowered.expr,
            window: lowered.atomic_window,
            is_aggregation: false,
            name: None,
            span: key_expr.span,
          }),
        )
        new_cid
      }
    }
    sorts.push({ direction, column: cid, })
  }
  Ok(sorts)
}

///|
/// `sort { a, -b }`
fn Resolver::apply_sort(
  self : Resolver,
  state : PipelineState,
  args : Array[@syntax.Expr],
  named_args : Array[@syntax.NamedArg],
  ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[PipelineState, SemanticError] {
  match reject_named_args("sort", named_args) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  if args.length() != 1 {
    return Err(
      SemanticError::new(
        InvalidArity,
        "`sort` expects 1 argument, got \{args.length()}",
        span,
      ),
    )
  }
  let sorts = match
    self.resolve_sort_keys(args[0], state.frame, state.transforms, ctx) {
    Ok(s) => s
    Err(e) => return Err(e)
  }
  state.frame.sort = sorts
  if state.frame.partition.is_empty() {
    state.transforms.push(Sort(sorts))
    state.sql_sort = sorts.copy()
    if state.in_window {
      state.sort_mutated_in_window = true
    }
  }
  Ok(state)
}

///|
/// Parse an integer literal string (supporting decimal, `0x`, `0b`, `0o`, and `_` separators).
fn parse_int64_literal(raw : String) -> Int64? {
  let chars : Array[Char] = []
  for ch in raw {
    if ch != '_' {
      chars.push(ch)
    }
  }
  if chars.is_empty() {
    return None
  }
  let mut base : Int64 = 10
  let mut start = 0
  if chars.length() >= 2 && chars[0] == '0' {
    match chars[1] {
      'x' | 'X' => {
        base = 16
        start = 2
      }
      'b' | 'B' => {
        base = 2
        start = 2
      }
      'o' | 'O' => {
        base = 8
        start = 2
      }
      _ => ()
    }
  }
  if start >= chars.length() {
    return None
  }
  let mut acc : Int64 = 0
  for i in start..<chars.length() {
    let ch = chars[i]
    let digit : Int64 = if ch >= '0' && ch <= '9' {
      (ch.to_int() - '0'.to_int()).to_int64()
    } else if ch >= 'a' && ch <= 'f' {
      (ch.to_int() - 'a'.to_int() + 10).to_int64()
    } else if ch >= 'A' && ch <= 'F' {
      (ch.to_int() - 'A'.to_int() + 10).to_int64()
    } else {
      return None
    }
    if digit >= base {
      return None
    }
    if acc > (9223372036854775807L - digit) / base {
      return None
    }
    acc = acc * base + digit
  }
  Some(acc)
}

///|
/// Evaluate a lowered `@rq.Expr` as a constant signed 64-bit integer if possible.
fn eval_const_int64(expr : @rq.Expr) -> Int64? {
  match expr.kind {
    Literal(Int(s)) => parse_int64_literal(s)
    Unary(Pos, inner) => eval_const_int64(inner)
    Unary(Neg, inner) =>
      match eval_const_int64(inner) {
        Some(v) => Some(-v)
        None => None
      }
    _ => None
  }
}

///|
fn make_signed_int_expr(val : Int64, span : @syntax.Span) -> @rq.Expr {
  if val < 0 {
    let mag = (-val).to_string()
    { kind: Unary(Neg, { kind: Literal(Int(mag)), span, }), span, }
  } else {
    { kind: Literal(Int(val.to_string())), span, }
  }
}

///|
/// `take N` or `take start..end` (1-based inclusive; rejects negative bounds and `start > end`).
fn Resolver::apply_take(
  self : Resolver,
  state : PipelineState,
  args : Array[@syntax.Expr],
  named_args : Array[@syntax.NamedArg],
  ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[PipelineState, SemanticError] {
  match reject_named_args("take", named_args) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  if args.length() != 1 {
    return Err(
      SemanticError::new(
        InvalidArity,
        "`take` expects 1 argument, got \{args.length()}",
        span,
      ),
    )
  }
  let dummy : Array[@rq.Transform] = []
  let lowered = match
    self.lower_expr(args[0], Frame::empty(), dummy, PureScalar, ctx) {
    Ok(l) => l
    Err(e) => return Err(e)
  }
  let (range_start, range_end) : (@rq.Expr?, @rq.Expr?) = match
    lowered.expr.kind {
    Range(start_opt, end_opt) => {
      if start_opt is None && end_opt is None {
        return Err(
          SemanticError::new(
            InvalidTakeRange,
            "unbounded range `..` is not valid in `take`",
            args[0].span,
          ),
        )
      }
      let start_val : Int64? = match start_opt {
        Some(s) =>
          match s.kind {
            Param(_) => None
            _ =>
              match eval_const_int64(s) {
                Some(v) if v >= 1 => Some(v)
                Some(v) =>
                  return Err(
                    SemanticError::new(
                      InvalidTakeRange,
                      "`take` range start must be >= 1 (1-based inclusive), got \{v}",
                      s.span,
                    ),
                  )
                None =>
                  return Err(
                    SemanticError::new(
                      InvalidTakeRange,
                      "`take` range start must be a positive integer",
                      s.span,
                    ),
                  )
              }
          }
        None => None
      }
      let end_val : Int64? = match end_opt {
        Some(e) =>
          match e.kind {
            Param(_) => None
            _ =>
              match eval_const_int64(e) {
                Some(v) if v >= 0 => Some(v)
                Some(v) =>
                  return Err(
                    SemanticError::new(
                      InvalidTakeRange,
                      "`take` range end cannot be negative, got \{v}",
                      e.span,
                    ),
                  )
                None =>
                  return Err(
                    SemanticError::new(
                      InvalidTakeRange,
                      "`take` range end must be a non-negative integer",
                      e.span,
                    ),
                  )
              }
          }
        None => None
      }
      match (start_val, end_val) {
        (Some(s), Some(e)) if s > e =>
          return Err(
            SemanticError::new(
              InvalidTakeRange,
              "invalid `take` range: start (\{s}) must be <= end (\{e})",
              args[0].span,
            ),
          )
        _ => ()
      }
      (start_opt, end_opt)
    }
    Param(_) => (None, Some(lowered.expr))
    _ =>
      match eval_const_int64(lowered.expr) {
        Some(v) if v >= 0 => (None, Some(lowered.expr))
        Some(v) =>
          return Err(
            SemanticError::new(
              InvalidTakeRange,
              "`take` count cannot be negative, got \{v}",
              args[0].span,
            ),
          )
        None =>
          return Err(
            SemanticError::new(
              InvalidTakeRange,
              "`take` expects a non-negative integer or 1-based range `start..end`",
              args[0].span,
            ),
          )
      }
  }
  state.transforms.push(
    Take({
      range_start,
      range_end,
      partition: state.frame.partition.copy(),
      sort: state.frame.sort.copy(),
    }),
  )
  Ok(state)
}

///|
/// Resolve partition key expressions (used by `group` and `window partition:...`),
/// materializing complex or explicitly assigned keys as `Compute` without mutating `Frame.columns`.
fn Resolver::resolve_partition_keys(
  self : Resolver,
  arg : @syntax.Expr,
  frame : Frame,
  transforms : Array[@rq.Transform],
  ctx : EvalCtx,
) -> Result[Array[Int32], SemanticError] {
  let items = match self.extract_items_with_ctx(arg, ctx) {
    Ok(it) => it
    Err(e) => return Err(e)
  }
  if items.is_empty() {
    return Err(
      SemanticError::new(
        InvalidArgument,
        "partition keys cannot be empty",
        arg.span,
      ),
    )
  }
  let cids : Array[Int32] = []
  let seen_cids : Map[Int32, Bool] = Map([])
  let seen_names : Map[String, Bool] = Map([])
  for pair in items {
    let (item_u, item_ctx) = pair
    let (key_name, rhs) : (String?, @syntax.Expr) = match item_u.kind {
      Assign(name, val) => (Some(name), val)
      _ => (None, item_u)
    }
    match key_name {
      Some(n) => {
        if seen_names.contains(n) {
          return Err(
            SemanticError::new(
              DuplicateColumn,
              "duplicate partition/group key `\{n}`",
              item_u.span,
            ),
          )
        }
        seen_names.set(n, true)
      }
      None => ()
    }
    let lowered = match
      self.lower_expr(rhs, frame, transforms, Row(false, false), item_ctx) {
      Ok(l) => l
      Err(e) => return Err(e)
    }
    let cid = match (key_name, lowered.expr.kind) {
      (None, ColumnRef(existing_cid)) => existing_cid
      _ => {
        let new_cid = match
          self.alloc_column(
            key_name,
            Computed(lowered.expr, Derived),
            item_u.span,
          ) {
          Ok(c) => c
          Err(e) => return Err(e)
        }
        transforms.push(
          Compute({
            id: new_cid,
            expr: lowered.expr,
            window: None,
            is_aggregation: false,
            name: key_name,
            span: item_u.span,
          }),
        )
        new_cid
      }
    }
    if seen_cids.contains(cid) {
      return Err(
        SemanticError::new(
          DuplicateColumn,
          "duplicate partition/group key column",
          item_u.span,
        ),
      )
    }
    seen_cids.set(cid, true)
    cids.push(cid)
  }
  Ok(cids)
}

///|
/// `group { keys } ( pipeline )`
fn Resolver::apply_group(
  self : Resolver,
  state : PipelineState,
  args : Array[@syntax.Expr],
  named_args : Array[@syntax.NamedArg],
  ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[PipelineState, SemanticError] {
  match reject_named_args("group", named_args) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  if args.length() != 2 {
    return Err(
      SemanticError::new(
        InvalidArity,
        "`group` expects 2 arguments (`keys` and inner pipeline), got \{args.length()}",
        span,
      ),
    )
  }
  let group_cids = match
    self.resolve_partition_keys(args[0], state.frame, state.transforms, ctx) {
    Ok(c) => c
    Err(e) => return Err(e)
  }
  let prev_partition = state.frame.partition.copy()
  let prev_sort = state.frame.sort.copy()
  let prev_window_frame = state.frame.window_frame
  let input_frame = state.frame.clone()
  // Match `prqlc 0.13.14`: entering `group` outside an enclosing `window` clears
  // any pending outer `Sort` immediately (sealing a preceding `ORDER BY ... LIMIT`
  // inside a CTE if needed) so neither inner transforms nor post-group stages
  // inherit or project stale outer sort keys.
  if prev_partition.is_empty() &&
    !state.in_window &&
    (!state.sql_sort.is_empty() || !prev_sort.is_empty()) {
    state.transforms.push(Sort([]))
    state.sql_sort = []
  }
  state.frame.partition = group_cids
  state.frame.sort = []
  let next_state = match self.apply_pipeline_stage(state, args[1], ctx) {
    Ok(s) => s
    Err(e) => return Err(e)
  }
  let did_aggregate = next_state.frame.partition != group_cids
  next_state.frame.partition = prev_partition
  if !did_aggregate {
    // Match `prqlc 0.13.14`: exiting `group` clears the logical window sort context.
    // Inside `window`, restore the enclosing window's entry physical SQL sort if an
    // earlier `sort` inside the same `window` overrode it (sealing any consumed
    // `sort | take` into a CTE while keeping the outer `ORDER BY` aligned with `prqlc`).
    next_state.frame.sort = []
    next_state.frame.window_frame = prev_window_frame
    self.restore_group_keys(next_state.frame, input_frame, group_cids)
    if prev_partition.is_empty() &&
      next_state.in_window &&
      next_state.sql_sort != next_state.window_entry_sql_sort {
      let restore_sort = next_state.window_entry_sql_sort.copy()
      next_state.transforms.push(Sort(restore_sort))
      next_state.sql_sort = restore_sort
    }
  }
  if next_state.in_window {
    next_state.sort_mutated_in_window = true
  }
  Ok(next_state)
}

///|
/// On exit from a non-aggregating `group`, match `prqlc` 0.13.14: the group
/// keys lead the output relation and always keep their original values, so an
/// inner `select` that drops a key cannot remove it and an inner `derive` that
/// reuses a key name cannot replace it. When an open wildcard already
/// projects the key, keep the inner column in the output and bind explicit
/// references to the original key.
fn Resolver::restore_group_keys(
  self : Resolver,
  frame : Frame,
  input_frame : Frame,
  group_cids : Array[Int32],
) -> Unit {
  let key_cols : Array[FrameColumn] = []
  let key_names : Array[(String, String?, Int32, Bool)] = []
  for cid in group_cids {
    let mut entry : FrameColumn? = None
    for col in input_frame.columns {
      match col {
        Single(_, c, _) if c == cid => {
          entry = Some(col)
          break
        }
        _ => ()
      }
    }
    let (name, alias_name, explicit) = match entry {
      Some(Single(n, _, a)) => (n, a, true)
      _ => {
        let meta_name = if cid >= 0 && cid < self.columns.length() {
          self.columns[cid].name
        } else {
          None
        }
        let mut alias_name : String? = None
        if cid >= 0 && cid < self.columns.length() {
          match self.columns[cid].origin {
            TableColumn(_, tref, _) =>
              for input in input_frame.inputs {
                if input.table_ref_id == tref {
                  alias_name = input.alias_name
                  break
                }
              }
            _ => ()
          }
        }
        (meta_name, alias_name, false)
      }
    }
    let covered_by_wildcard = !explicit &&
      name is Some(n) &&
      frame.columns
      .iter()
      .any(fn(col) {
        match col {
          All(_, _, tref, wc_cid) =>
            self.lookup_materialized_wildcard_column(tref, wc_cid, n) ==
            Some(cid)
          Single(_, _, _) => false
        }
      })
    match name {
      Some(n) => key_names.push((n, alias_name, cid, covered_by_wildcard))
      None => ()
    }
    if !covered_by_wildcard {
      key_cols.push(Single(name, cid, alias_name))
    }
  }
  let rest : Array[FrameColumn] = []
  for col in frame.columns {
    match col {
      Single(n, cid, a) => {
        if group_cids.contains(cid) {
          continue
        }
        let mut keep = true
        for key in key_names {
          let (key_name, key_alias, key_cid, covered_by_wildcard) = key
          if n == Some(key_name) && (a is None || a == key_alias) {
            if covered_by_wildcard {
              self.open_group_keys.set(cid, key_cid)
            } else {
              keep = false
            }
            break
          }
        }
        if keep {
          rest.push(col)
        }
      }
      All(_, _, _, _) => rest.push(col)
    }
  }
  frame.columns.clear()
  for col in key_cols {
    frame.columns.push(col)
  }
  for col in rest {
    frame.columns.push(col)
  }
}

///|
/// `aggregate { agg1 = sum x, ... }`
/// Fixed output column order: group keys first, followed by aggregate columns.
/// Forbids non-aggregated bare columns (`NonAggregatedColumn`) and nested
/// aggregations (`NestedAggregation`); permits group keys, `s"..."`, and arithmetic
/// combining aggregations (e.g. `sum a / sum b`).
fn Resolver::apply_aggregate(
  self : Resolver,
  state : PipelineState,
  args : Array[@syntax.Expr],
  named_args : Array[@syntax.NamedArg],
  ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[PipelineState, SemanticError] {
  match reject_named_args("aggregate", named_args) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  if args.length() != 1 {
    return Err(
      SemanticError::new(
        InvalidArity,
        "`aggregate` expects 1 argument, got \{args.length()}",
        span,
      ),
    )
  }
  let items = match self.extract_items_with_ctx(args[0], ctx) {
    Ok(it) => it
    Err(e) => return Err(e)
  }
  if items.is_empty() {
    return Err(
      SemanticError::new(
        InvalidArgument,
        "`aggregate` requires at least one aggregation expression",
        args[0].span,
      ),
    )
  }
  let partition_cids = state.frame.partition.copy()
  let out_cols : Array[FrameColumn] = []
  let group_key_names : Map[String, Bool] = Map([])
  for pcid in partition_cids {
    let (frame_name, frame_alias) = state.frame.lookup_cid_info(pcid)
    let col_name = match frame_name {
      Some(n) => Some(n)
      None => self.columns[pcid].name
    }
    match col_name {
      Some(n) => {
        if group_key_names.contains(n) {
          return Err(
            SemanticError::new(
              DuplicateColumn,
              "duplicate group key column name `\{n}` in `aggregate`",
              span,
            ),
          )
        }
        group_key_names.set(n, true)
      }
      None => ()
    }
    out_cols.push(Single(col_name, pcid, frame_alias))
  }
  let agg_start_idx = out_cols.length()
  let local_agg_computes : Map[Int32, Int32] = Map([])
  let agg_cids : Array[Int32] = []
  for pair in items {
    let (item_u, item_ctx) = pair
    let (col_name, rhs) : (String?, @syntax.Expr) = match item_u.kind {
      Assign(name, val) => (Some(name), val)
      _ => (None, item_u)
    }
    match col_name {
      Some(n) => {
        if group_key_names.contains(n) {
          return Err(
            SemanticError::new(
              DuplicateColumn,
              "duplicate column name `\{n}` in `aggregate`",
              item_u.span,
            ),
          )
        }
        // Demote any earlier aggregate item with the same alias to anonymous (`None`),
        // or reject immediately when `strict_duplicate_aliases` is enabled.
        for i in agg_start_idx..<out_cols.length() {
          match out_cols[i] {
            Single(Some(prev_n), prev_cid, _) if prev_n == n => {
              if self.policy.strict_duplicate_aliases {
                return Err(
                  SemanticError::new(
                    DuplicateColumn,
                    "duplicate column name `\{n}` in `aggregate`",
                    item_u.span,
                  ),
                )
              }
              match local_agg_computes.get(prev_cid) {
                Some(tr_idx) =>
                  match state.transforms[tr_idx] {
                    Compute(c) =>
                      state.transforms[tr_idx] = Compute({ ..c, name: None, })
                    _ => ()
                  }
                None => ()
              }
              let prev_meta = self.columns[prev_cid]
              self.columns[prev_cid] = { ..prev_meta, name: None, }
              out_cols[i] = Single(None, prev_cid, None)
            }
            _ => ()
          }
        }
      }
      None => ()
    }
    let lowered = match
      self.lower_expr(
        rhs,
        state.frame,
        state.transforms,
        Aggregate(partition_cids),
        item_ctx,
      ) {
      Ok(l) => l
      Err(e) => return Err(e)
    }
    let cid = match
      self.alloc_column(
        col_name,
        Computed(lowered.expr, Aggregated),
        item_u.span,
      ) {
      Ok(c) => c
      Err(e) => return Err(e)
    }
    let tr_idx = state.transforms.length()
    state.transforms.push(
      Compute({
        id: cid,
        expr: lowered.expr,
        window: None,
        is_aggregation: true,
        name: col_name,
        span: item_u.span,
      }),
    )
    local_agg_computes.set(cid, tr_idx)
    agg_cids.push(cid)
    out_cols.push(Single(col_name, cid, None))
  }
  state.transforms.push(Aggregate(partition_cids, agg_cids))
  state.frame = {
    columns: out_cols,
    inputs: state.frame.inputs,
    sort: [],
    partition: [],
    window_frame: None,
  }
  state.sql_sort = []
  state.window_entry_sql_sort = []
  state.reset_window_sort_anchor = true
  if state.in_window {
    state.sort_mutated_in_window = true
  }
  Ok(state)
}

///|
/// `window rows:... range:... expanding:true rolling:N partition:... sort:... ( pipeline )`
fn Resolver::apply_window(
  self : Resolver,
  state : PipelineState,
  args : Array[@syntax.Expr],
  named_args : Array[@syntax.NamedArg],
  ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[PipelineState, SemanticError] {
  if args.length() != 1 {
    return Err(
      SemanticError::new(
        InvalidArity,
        "`window` expects 1 positional argument (inner pipeline), got \{args.length()}",
        span,
      ),
    )
  }
  let seen : Map[String, Bool] = Map([])
  let mut rows_arg : @syntax.Expr? = None
  let mut range_arg : @syntax.Expr? = None
  let mut expanding_arg : @syntax.Expr? = None
  let mut rolling_arg : @syntax.Expr? = None
  let mut partition_arg : @syntax.Expr? = None
  let mut sort_arg : @syntax.Expr? = None
  for na in named_args {
    if seen.contains(na.name) {
      return Err(
        SemanticError::new(
          DuplicateNamedArg,
          "duplicate named argument `\{na.name}` in `window`",
          na.span,
        ),
      )
    }
    seen.set(na.name, true)
    match na.name {
      "rows" => rows_arg = Some(na.value)
      "range" => range_arg = Some(na.value)
      "expanding" => expanding_arg = Some(na.value)
      "rolling" => rolling_arg = Some(na.value)
      "partition" => partition_arg = Some(na.value)
      "sort" => sort_arg = Some(na.value)
      other =>
        return Err(
          SemanticError::new(
            UnknownNamedArg,
            "unknown named argument `\{other}` in `window`",
            na.span,
            hint="valid `window` options are `rows`, `range`, `expanding`, `rolling`, `partition`, `sort`",
          ),
        )
    }
  }
  let mut frame_spec_count : Int32 = 0
  if rows_arg is Some(_) {
    frame_spec_count += 1
  }
  if range_arg is Some(_) {
    frame_spec_count += 1
  }
  if expanding_arg is Some(_) {
    frame_spec_count += 1
  }
  if rolling_arg is Some(_) {
    frame_spec_count += 1
  }
  if frame_spec_count > 1 {
    return Err(
      SemanticError::new(
        InvalidWindowSpec,
        "`rows`, `range`, `expanding`, and `rolling` are mutually exclusive in `window`",
        span,
      ),
    )
  }
  let dummy : Array[@rq.Transform] = []
  let new_window_frame : @rq.WindowFrame? = match rows_arg {
    Some(r_expr) =>
      match self.parse_window_range_spec(Rows, r_expr, ctx) {
        Ok(wf) => Some(wf)
        Err(e) => return Err(e)
      }
    None =>
      match range_arg {
        Some(rg_expr) =>
          match self.parse_window_range_spec(Range, rg_expr, ctx) {
            Ok(wf) => Some(wf)
            Err(e) => return Err(e)
          }
        None =>
          match expanding_arg {
            Some(exp_expr) => {
              let lowered = match
                self.lower_expr(
                  exp_expr,
                  Frame::empty(),
                  dummy,
                  PureScalar,
                  ctx,
                ) {
                Ok(l) => l
                Err(e) => return Err(e)
              }
              match lowered.expr.kind {
                Literal(Bool(true)) =>
                  Some({
                    kind: Rows,
                    start: None,
                    end: Some(make_signed_int_expr(0, exp_expr.span)),
                  })
                Literal(Bool(false)) => None
                _ =>
                  return Err(
                    SemanticError::new(
                      InvalidWindowSpec,
                      "`expanding` in `window` expects a boolean literal (`true` or `false`)",
                      exp_expr.span,
                    ),
                  )
              }
            }
            None =>
              match rolling_arg {
                Some(roll_expr) => {
                  let lowered = match
                    self.lower_expr(
                      roll_expr,
                      Frame::empty(),
                      dummy,
                      PureScalar,
                      ctx,
                    ) {
                    Ok(l) => l
                    Err(e) => return Err(e)
                  }
                  match eval_const_int64(lowered.expr) {
                    Some(n) if n >= 1 =>
                      Some({
                        kind: Rows,
                        start: Some(
                          make_signed_int_expr(-(n - 1), roll_expr.span),
                        ),
                        end: Some(make_signed_int_expr(0, roll_expr.span)),
                      })
                    _ =>
                      return Err(
                        SemanticError::new(
                          InvalidWindowSpec,
                          "`rolling` in `window` expects an integer >= 1",
                          roll_expr.span,
                        ),
                      )
                  }
                }
                None => state.frame.window_frame
              }
          }
      }
  }
  let prev_partition = state.frame.partition.copy()
  let prev_sort = state.frame.sort.copy()
  let prev_window_frame = state.frame.window_frame
  let prev_in_window = state.in_window
  let prev_sort_mutated = state.sort_mutated_in_window
  let prev_window_entry_sql_sort = state.window_entry_sql_sort.copy()
  let prev_reset_anchor = state.reset_window_sort_anchor
  match partition_arg {
    Some(p_expr) => {
      let part_cids = match
        self.resolve_partition_keys(p_expr, state.frame, state.transforms, ctx) {
        Ok(c) => c
        Err(e) => return Err(e)
      }
      state.frame.partition = part_cids
    }
    None => ()
  }
  match sort_arg {
    Some(s_expr) => {
      let sort_keys = match
        self.resolve_sort_keys(s_expr, state.frame, state.transforms, ctx) {
        Ok(s) => s
        Err(e) => return Err(e)
      }
      state.frame.sort = sort_keys
    }
    None => ()
  }
  state.frame.window_frame = new_window_frame
  state.in_window = true
  state.sort_mutated_in_window = false
  state.window_entry_sql_sort = state.sql_sort.copy()
  state.reset_window_sort_anchor = false
  let next_state = match self.apply_pipeline_stage(state, args[0], ctx) {
    Ok(s) => s
    Err(e) => return Err(e)
  }
  let inner_mutated_sort = next_state.sort_mutated_in_window
  let inner_reset_anchor = next_state.reset_window_sort_anchor
  next_state.frame.partition = prev_partition
  if !inner_mutated_sort {
    next_state.frame.sort = prev_sort
  }
  next_state.frame.window_frame = prev_window_frame
  next_state.in_window = prev_in_window
  next_state.sort_mutated_in_window = prev_sort_mutated || inner_mutated_sort
  if inner_reset_anchor {
    next_state.window_entry_sql_sort = []
    next_state.reset_window_sort_anchor = true
  } else {
    next_state.window_entry_sql_sort = prev_window_entry_sql_sort
    next_state.reset_window_sort_anchor = prev_reset_anchor
  }
  Ok(next_state)
}

///|
fn Resolver::parse_window_range_spec(
  self : Resolver,
  kind : @rq.WindowKind,
  expr : @syntax.Expr,
  ctx : EvalCtx,
) -> Result[@rq.WindowFrame, SemanticError] {
  let dummy : Array[@rq.Transform] = []
  let lowered = match
    self.lower_expr(expr, Frame::empty(), dummy, PureScalar, ctx) {
    Ok(l) => l
    Err(e) => return Err(e)
  }
  match lowered.expr.kind {
    Range(start_opt, end_opt) => {
      let s_val = match start_opt {
        Some(s) => eval_const_int64(s)
        None => None
      }
      let e_val = match end_opt {
        Some(e) => eval_const_int64(e)
        None => None
      }
      match (s_val, e_val) {
        (Some(sv), Some(ev)) if sv > ev =>
          return Err(
            SemanticError::new(
              InvalidWindowSpec,
              "invalid window frame range: start (\{sv}) must be <= end (\{ev})",
              expr.span,
            ),
          )
        _ => ()
      }
      Ok({ kind, start: start_opt, end: end_opt, })
    }
    _ =>
      Err(
        SemanticError::new(
          InvalidWindowSpec,
          "window frame bound must be a range such as `-2..0`, `..0`, `0..`, or `..`",
          expr.span,
        ),
      )
  }
}

///|
/// `join [side:inner|left|right|full] <relation> (<condition>)`
fn Resolver::apply_join(
  self : Resolver,
  state : PipelineState,
  args : Array[@syntax.Expr],
  named_args : Array[@syntax.NamedArg],
  ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[PipelineState, SemanticError] {
  let mut side : @rq.JoinSide = Inner
  let mut saw_side = false
  for na in named_args {
    match na.name {
      "side" => {
        if saw_side {
          return Err(
            SemanticError::new(
              DuplicateNamedArg,
              "duplicate `side` named argument in `join`",
              na.span,
            ),
          )
        }
        saw_side = true
        let (side_expr, _) = match self.unwrap_syntax_arg(na.value, ctx) {
          Ok(pair) => pair
          Err(e) => return Err(e)
        }
        side = match side_expr.kind {
          Ident(["inner"]) => Inner
          Ident(["left"]) => Left
          Ident(["right"]) => Right
          Ident(["full"]) => Full
          _ =>
            return Err(
              SemanticError::new(
                InvalidArgument,
                "invalid `join` side; expected `inner`, `left`, `right`, or `full`",
                na.value.span,
              ),
            )
        }
      }
      other =>
        return Err(
          SemanticError::new(
            UnknownNamedArg,
            "unknown named argument `\{other}` in `join`",
            na.span,
            hint="the only named argument accepted by `join` is `side`",
          ),
        )
    }
  }
  if args.length() == 1 {
    return Err(
      SemanticError::new(
        MissingJoinCondition,
        "`join` requires a join condition as its second argument",
        span,
        hint="add a condition such as `(==id)` or `(this.dept_id == that.id)`",
      ),
    )
  }
  if args.length() != 2 {
    return Err(
      SemanticError::new(
        InvalidArity,
        "`join` expects 2 positional arguments (`table` and `condition`), got \{args.length()}",
        span,
      ),
    )
  }
  let (right_tref, right_frame) = match
    self.resolve_relation_arg(args[0], ctx, true) {
    Ok(pair) => pair
    Err(e) => return Err(e)
  }
  let left_frame = state.frame
  let dummy : Array[@rq.Transform] = []
  let cond_lowered = match
    self.lower_expr(
      args[1],
      left_frame,
      dummy,
      Join(left_frame, right_frame),
      ctx,
    ) {
    Ok(l) => l
    Err(e) => return Err(e)
  }
  state.transforms.push(Join(side, right_tref, cond_lowered.expr, span))
  // Merge left and right frames; count every added column against `max_expansion_steps`
  // to intercept exponential column-width join bombs (`t1 = t0 join t0`).
  let merged_cols : Array[FrameColumn] = []
  for fc in left_frame.columns {
    match self.step(span) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
    merged_cols.push(fc)
  }
  for fc in right_frame.columns {
    match self.step(span) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
    merged_cols.push(fc)
  }
  let merged_inputs : Array[FrameInput] = []
  for inp in left_frame.inputs {
    merged_inputs.push(inp)
  }
  for inp in right_frame.inputs {
    merged_inputs.push(inp)
  }
  state.frame = {
    columns: merged_cols,
    inputs: merged_inputs,
    sort: left_frame.sort,
    partition: left_frame.partition,
    window_frame: left_frame.window_frame,
  }
  Ok(state)
}

///|
/// `append` (`UNION ALL`), `remove` (`EXCEPT`), and `intersect` (`INTERSECT`).
fn Resolver::apply_set_op(
  self : Resolver,
  state : PipelineState,
  kind : @rq.SetOpKind,
  args : Array[@syntax.Expr],
  named_args : Array[@syntax.NamedArg],
  ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[PipelineState, SemanticError] {
  let op_name = match kind {
    Append => "append"
    Remove => "remove"
    Intersect => "intersect"
  }
  match reject_named_args(op_name, named_args) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  if args.length() != 1 {
    return Err(
      SemanticError::new(
        InvalidArity,
        "`\{op_name}` expects 1 argument, got \{args.length()}",
        span,
      ),
    )
  }
  let (bottom_tref, bottom_frame) = match
    self.resolve_relation_arg(args[0], ctx, true) {
    Ok(pair) => pair
    Err(e) => return Err(e)
  }
  let top_frame = state.frame
  let top_closed = top_frame.is_closed()
  let bottom_closed = bottom_frame.is_closed()
  let mapping : Array[(Int32, Int32, Int32)] = []
  let new_cols : Array[FrameColumn] = []
  if top_closed && bottom_closed {
    if top_frame.columns.is_empty() ||
      top_frame.columns.length() != bottom_frame.columns.length() {
      return Err(
        SemanticError::new(
          InvalidSetOp,
          "`\{op_name}` requires both sides to have the same number of columns (left has \{top_frame.columns.length()}, right has \{bottom_frame.columns.length()})",
          span,
        ),
      )
    }
    for i in 0..<top_frame.columns.length() {
      let (l_name, l_cid) = match top_frame.columns[i] {
        Single(n, c, _) => (n, c)
        All(_, _, _, c) => (None, c)
      }
      let (r_name, r_cid) = match bottom_frame.columns[i] {
        Single(n, c, _) => (n, c)
        All(_, _, _, c) => (None, c)
      }
      let out_name = match l_name {
        Some(_) => l_name
        None => r_name
      }
      let out_cid = match
        self.alloc_column(out_name, SetOp(kind, l_cid, r_cid), span) {
        Ok(c) => c
        Err(e) => return Err(e)
      }
      mapping.push((out_cid, l_cid, r_cid))
      new_cols.push(Single(out_name, out_cid, None))
    }
  } else if top_closed {
    // Top is closed; bottom contains wildcard. Pair each top column against bottom's
    // positional column if available, falling back to bottom's wildcard cid.
    let bottom_wc_cid = find_first_wildcard_cid(bottom_frame)
    for i in 0..<top_frame.columns.length() {
      let (l_name, l_cid) = match top_frame.columns[i] {
        Single(n, c, _) => (n, c)
        All(_, _, _, c) => (None, c)
      }
      let r_cid = if i < bottom_frame.columns.length() {
        match bottom_frame.columns[i] {
          Single(_, c, _) => c
          All(_, _, _, c) => c
        }
      } else {
        bottom_wc_cid
      }
      let out_cid = match
        self.alloc_column(l_name, SetOp(kind, l_cid, r_cid), span) {
        Ok(c) => c
        Err(e) => return Err(e)
      }
      mapping.push((out_cid, l_cid, r_cid))
      new_cols.push(Single(l_name, out_cid, None))
    }
  } else if bottom_closed {
    // Top contains wildcard; bottom is closed. Use bottom's column schema.
    let top_wc_cid = find_first_wildcard_cid(top_frame)
    for i in 0..<bottom_frame.columns.length() {
      let (r_name, r_cid) = match bottom_frame.columns[i] {
        Single(n, c, _) => (n, c)
        All(_, _, _, c) => (None, c)
      }
      let l_cid = if i < top_frame.columns.length() {
        match top_frame.columns[i] {
          Single(_, c, _) => c
          All(_, _, _, c) => c
        }
      } else {
        top_wc_cid
      }
      let out_cid = match
        self.alloc_column(r_name, SetOp(kind, l_cid, r_cid), span) {
        Ok(c) => c
        Err(e) => return Err(e)
      }
      mapping.push((out_cid, l_cid, r_cid))
      new_cols.push(Single(r_name, out_cid, None))
    }
  } else {
    // Both sides contain wildcards (e.g. `from a | append b`).
    let bottom_wc_cid = find_first_wildcard_cid(bottom_frame)
    for fc in top_frame.columns {
      match fc {
        Single(name, l_cid, _) => {
          let r_cid = match name {
            Some(col_name) =>
              match bottom_frame.find_single(col_name) {
                FoundSingle(bcid, _, _) => bcid
                _ => bottom_wc_cid
              }
            None => bottom_wc_cid
          }
          let out_cid = match
            self.alloc_column(name, SetOp(kind, l_cid, r_cid), span) {
            Ok(c) => c
            Err(e) => return Err(e)
          }
          mapping.push((out_cid, l_cid, r_cid))
          new_cols.push(Single(name, out_cid, None))
        }
        All(_, tid, tref_id, l_wc_cid) => {
          let out_wc_cid = match
            self.alloc_column(None, SetOp(kind, l_wc_cid, bottom_wc_cid), span) {
            Ok(c) => c
            Err(e) => return Err(e)
          }
          self.wildcard_origins.set(
            out_wc_cid,
            SetOpWildcard(kind, l_wc_cid, bottom_wc_cid),
          )
          mapping.push((out_wc_cid, l_wc_cid, bottom_wc_cid))
          new_cols.push(All(None, tid, tref_id, out_wc_cid))
        }
      }
    }
  }
  if !top_closed && !top_frame.columns.is_empty() {
    let top_cids : Array[Int32] = []
    for fc in top_frame.columns {
      match fc {
        Single(_, c, _) => top_cids.push(c)
        All(_, _, _, c) => top_cids.push(c)
      }
    }
    state.transforms.push(Select(top_cids))
  }
  state.transforms.push(SetOp(kind, bottom_tref, mapping, span))
  state.frame = {
    columns: new_cols,
    inputs: top_frame.inputs,
    sort: [],
    partition: [],
    window_frame: None,
  }
  state.sql_sort = []
  state.window_entry_sql_sort = []
  state.reset_window_sort_anchor = true
  if state.in_window {
    state.sort_mutated_in_window = true
  }
  Ok(state)
}

///|
fn find_first_wildcard_cid(frame : Frame) -> Int32 {
  for col in frame.columns {
    match col {
      All(_, _, _, wc_cid) => return wc_cid
      Single(_, _, _) => ()
    }
  }
  if !frame.columns.is_empty() {
    match frame.columns[0] {
      Single(_, cid, _) => cid
      All(_, _, _, wc_cid) => wc_cid
    }
  } else {
    0
  }
}

///|
/// `loop ( step_pipeline )`
/// Lowers into a recursive `TableDecl` with `RelationKind::Loop(initial, self_ref, step)`
/// (`prefer_cte: true`), connects the main pipeline via `From(loop_tref)`, and records
/// `ColumnOrigin::LoopCol(initial_cid, step_cid)` for every output column.
fn Resolver::apply_loop(
  self : Resolver,
  state : PipelineState,
  args : Array[@syntax.Expr],
  named_args : Array[@syntax.NamedArg],
  ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[PipelineState, SemanticError] {
  match reject_named_args("loop", named_args) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  if args.length() != 1 {
    return Err(
      SemanticError::new(
        InvalidArity,
        "`loop` expects 1 argument (recursive step pipeline), got \{args.length()}",
        span,
      ),
    )
  }
  // 1. Obtain `initial` TableRef and its column frame.
  // Reuse `existing_tref` ONLY when the pre-loop pipeline is a bare `From(existing_tref)`
  // whose original column list matches `state.frame.to_select_cids()` 1-to-1; otherwise
  // emit `Select(init_cids)` into a dedicated initial `TableDecl` so preceding `select`/`select !{...}`
  // projections are never silently dropped.
  let pre_select_cids = state.frame.to_select_cids()
  let can_reuse_from : @rq.TableRef? = if state.transforms.length() == 1 {
    match state.transforms[0] {
      From(existing_tref) => {
        let decl_cols = self.tables[existing_tref.source].relation.columns
        if existing_tref.columns.length() == pre_select_cids.length() &&
          decl_cols.length() == pre_select_cids.length() {
          let mut exact_match = true
          for i in 0..<pre_select_cids.length() {
            if existing_tref.columns[i].1 != pre_select_cids[i] {
              exact_match = false
              break
            }
          }
          if exact_match {
            Some(existing_tref)
          } else {
            None
          }
        } else {
          None
        }
      }
      _ => None
    }
  } else {
    None
  }
  let (initial_tref, initial_frame) : (@rq.TableRef, Frame) = match
    can_reuse_from {
    Some(existing_tref) => (existing_tref, state.frame)
    None => {
      let init_cols = state.frame.to_relation_columns()
      state.transforms.push(Select(pre_select_cids))
      let init_rel : @rq.Relation = {
        kind: Pipeline(state.transforms),
        columns: init_cols,
        span,
      }
      let init_tid = match self.register_table(None, init_rel, true, span) {
        Ok(t) => t
        Err(e) => return Err(e)
      }
      match self.instantiate_table_ref(init_tid, None, span) {
        Ok(pair) => pair
        Err(e) => return Err(e)
      }
    }
  }
  // 2. Reserve `loop_tid` so `self_ref.source == loop_tid`.
  let loop_tid = match self.reserve_cte_table(span) {
    Ok(t) => t
    Err(e) => return Err(e)
  }
  // 3. Build recursive self-reference `self_ref` mirroring `initial_frame`.
  let self_ref_id = self.alloc_table_ref_id()
  let self_ref_cols : Array[(@rq.RelationColumn, Int32)] = []
  let step_frame_cols : Array[FrameColumn] = []
  let self_col_cache : Map[String, Int32] = Map([])
  for fc in initial_frame.columns {
    match fc {
      Single(name, _, _) => {
        let cname = match name {
          Some(n) => n
          None => ""
        }
        let scid = match
          self.alloc_column(
            name,
            TableColumn(loop_tid, self_ref_id, cname),
            span,
          ) {
          Ok(c) => c
          Err(e) => return Err(e)
        }
        self_ref_cols.push((Single(name), scid))
        step_frame_cols.push(Single(name, scid, None))
        match name {
          Some(n) => self_col_cache.set(n, scid)
          None => ()
        }
      }
      All(_, _, _, _) => {
        let swc_cid = match
          self.alloc_column(None, TableWildcard(loop_tid, self_ref_id), span) {
          Ok(c) => c
          Err(e) => return Err(e)
        }
        self_ref_cols.push((Wildcard, swc_cid))
        step_frame_cols.push(All(None, loop_tid, self_ref_id, swc_cid))
        self.wildcard_origins.set(swc_cid, Table(loop_tid, self_ref_id))
      }
    }
  }
  self.table_ref_columns.set(self_ref_id, self_ref_cols)
  self.tref_col_cache.set(self_ref_id, self_col_cache)
  let self_ref : @rq.TableRef = {
    id: self_ref_id,
    source: loop_tid,
    columns: self_ref_cols,
    name: None,
  }
  let init_step_state : PipelineState = {
    transforms: [From(self_ref)],
    frame: {
      columns: step_frame_cols,
      inputs: [
        { alias_name: None, table_id: loop_tid, table_ref_id: self_ref_id, },
      ],
      sort: [],
      partition: [],
      window_frame: None,
    },
    in_window: false,
    sort_mutated_in_window: false,
    sql_sort: [],
    window_entry_sql_sort: [],
    reset_window_sort_anchor: false,
  }
  // 4. Lower the recursive `step` pipeline and terminate with `Transform::Select`.
  let step_state = match
    self.apply_pipeline_stage(init_step_state, args[0], ctx) {
    Ok(s) => s
    Err(e) => return Err(e)
  }
  let step_select_cids = step_state.frame.to_select_cids()
  step_state.transforms.push(Select(step_select_cids))
  // 5. Verify column compatibility between `initial` and `step`.
  let init_closed = initial_frame.is_closed()
  let step_closed = step_state.frame.is_closed()
  if init_closed &&
    step_closed &&
    initial_frame.columns.length() != step_state.frame.columns.length() {
    return Err(
      SemanticError::new(
        InvalidTransform,
        "`loop` step produces \{step_state.frame.columns.length()} column(s), but initial relation has \{initial_frame.columns.length()}",
        span,
      ),
    )
  }
  // 6. Finalize the recursive `TableDecl` (`prefer_cte: true`).
  let loop_rel_cols = if init_closed {
    initial_frame.to_relation_columns()
  } else if step_closed {
    step_state.frame.to_relation_columns()
  } else {
    initial_frame.to_relation_columns()
  }
  let loop_rel : @rq.Relation = {
    kind: Loop(initial_tref, self_ref, step_state.transforms),
    columns: loop_rel_cols,
    span,
  }
  self.tables[loop_tid] = {
    id: loop_tid,
    name: None,
    relation: loop_rel,
    prefer_cte: true,
  }
  // 7. Create `loop_tref` and allocate `LoopCol(initial_cid, step_cid)` columns.
  let loop_tref_id = self.alloc_table_ref_id()
  let loop_ref_cols : Array[(@rq.RelationColumn, Int32)] = []
  let out_frame_cols : Array[FrameColumn] = []
  let loop_col_cache : Map[String, Int32] = Map([])
  let init_wc_fallback = find_first_wildcard_cid(initial_frame)
  let step_wc_fallback = find_first_wildcard_cid(step_state.frame)
  if init_closed {
    for i in 0..<initial_frame.columns.length() {
      let (i_name, i_cid) = match initial_frame.columns[i] {
        Single(n, c, _) => (n, c)
        All(_, _, _, c) => (None, c)
      }
      let s_cid = if i < step_select_cids.length() {
        step_select_cids[i]
      } else {
        step_wc_fallback
      }
      let out_cid = match
        self.alloc_column(i_name, LoopCol(i_cid, s_cid), span) {
        Ok(c) => c
        Err(e) => return Err(e)
      }
      loop_ref_cols.push((Single(i_name), out_cid))
      out_frame_cols.push(Single(i_name, out_cid, None))
      match i_name {
        Some(n) => loop_col_cache.set(n, out_cid)
        None => ()
      }
    }
  } else if step_closed {
    for i in 0..<step_state.frame.columns.length() {
      let (s_name, s_cid) = match step_state.frame.columns[i] {
        Single(n, c, _) => (n, c)
        All(_, _, _, c) => (None, c)
      }
      let i_cid = if i < initial_frame.columns.length() {
        match initial_frame.columns[i] {
          Single(_, c, _) => c
          All(_, _, _, c) => c
        }
      } else {
        init_wc_fallback
      }
      let out_cid = match
        self.alloc_column(s_name, LoopCol(i_cid, s_cid), span) {
        Ok(c) => c
        Err(e) => return Err(e)
      }
      loop_ref_cols.push((Single(s_name), out_cid))
      out_frame_cols.push(Single(s_name, out_cid, None))
      match s_name {
        Some(n) => loop_col_cache.set(n, out_cid)
        None => ()
      }
    }
  } else {
    for fc in initial_frame.columns {
      match fc {
        Single(name, i_cid, _) => {
          let out_cid = match
            self.alloc_column(name, LoopCol(i_cid, step_wc_fallback), span) {
            Ok(c) => c
            Err(e) => return Err(e)
          }
          loop_ref_cols.push((Single(name), out_cid))
          out_frame_cols.push(Single(name, out_cid, None))
          match name {
            Some(n) => loop_col_cache.set(n, out_cid)
            None => ()
          }
        }
        All(_, _, _, i_wc) => {
          let out_wc = match
            self.alloc_column(None, LoopCol(i_wc, step_wc_fallback), span) {
            Ok(c) => c
            Err(e) => return Err(e)
          }
          self.wildcard_origins.set(
            out_wc,
            LoopWildcard(loop_tref_id, i_wc, step_wc_fallback),
          )
          loop_ref_cols.push((Wildcard, out_wc))
          out_frame_cols.push(All(None, loop_tid, loop_tref_id, out_wc))
        }
      }
    }
  }
  self.table_ref_columns.set(loop_tref_id, loop_ref_cols)
  self.tref_col_cache.set(loop_tref_id, loop_col_cache)
  let loop_tref : @rq.TableRef = {
    id: loop_tref_id,
    source: loop_tid,
    columns: loop_ref_cols,
    name: None,
  }
  Ok({
    transforms: [From(loop_tref)],
    frame: {
      columns: out_frame_cols,
      inputs: [
        { alias_name: None, table_id: loop_tid, table_ref_id: loop_tref_id, },
      ],
      sort: [],
      partition: [],
      window_frame: None,
    },
    in_window: false,
    sort_mutated_in_window: false,
    sql_sort: [],
    window_entry_sql_sort: [],
    reset_window_sort_anchor: false,
  })
}

///|
/// Return the child lowering mode (disabling `top_level_atomic_ok` so nested
/// window/aggregate calls hoist into anonymous atomic `Compute` transforms).
fn child_mode(mode : ExprMode) -> ExprMode {
  match mode {
    Row(allow_win, _) => Row(allow_win, false)
    other => other
  }
}

///|
/// Core expression lowering routine covering all `@syntax.ExprKind` variants,
/// `Paren` stripping, `std.*` & `as` casts, `Binary(RegexSearch|In)` normalization,
/// `Case` trailing `true` lowering, scalar pipelines, `BoundExpr` macro expansion,
/// and atomic window `Compute` splitting.
fn Resolver::lower_expr(
  self : Resolver,
  expr : @syntax.Expr,
  frame : Frame,
  transforms : Array[@rq.Transform],
  mode : ExprMode,
  ctx : EvalCtx,
) -> Result[LoweredExpr, SemanticError] {
  let unwrapped = strip_parens(expr)
  let span = unwrapped.span
  let counts_depth = match unwrapped.kind {
    Literal(_) | Param(_) | Ident(_) => false
    _ => true
  }
  if counts_depth {
    match self.enter_eval_depth(span) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
  }
  let res = self.lower_expr_inner(unwrapped, frame, transforms, mode, ctx, span)
  if counts_depth {
    self.leave_eval_depth()
  }
  res
}

///|
fn Resolver::lower_expr_inner(
  self : Resolver,
  unwrapped : @syntax.Expr,
  frame : Frame,
  transforms : Array[@rq.Transform],
  mode : ExprMode,
  ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[LoweredExpr, SemanticError] {
  match unwrapped.kind {
    Literal(lit) =>
      Ok({ expr: { kind: Literal(lit), span, }, atomic_window: None, })
    Param(p) => Ok({ expr: { kind: Param(p), span, }, atomic_window: None, })
    Ident(parts) => self.lower_ident(parts, frame, transforms, mode, ctx, span)
    Unary(op, inner) =>
      match op {
        EqSelf =>
          match mode {
            Join(left, right) =>
              self.lower_join_self_eq(inner, left, right, ctx, span)
            _ =>
              Err(
                SemanticError::new(
                  InvalidJoinSelfEq,
                  "`==col` self-equality shorthand is only valid inside a `join` condition",
                  span,
                ),
              )
          }
        Neg => {
          let sub = match
            self.lower_expr(inner, frame, transforms, child_mode(mode), ctx) {
            Ok(l) => l
            Err(e) => return Err(e)
          }
          Ok({
            expr: { kind: Unary(Neg, sub.expr), span, },
            atomic_window: None,
          })
        }
        Pos => {
          let sub = match
            self.lower_expr(inner, frame, transforms, child_mode(mode), ctx) {
            Ok(l) => l
            Err(e) => return Err(e)
          }
          Ok({
            expr: { kind: Unary(Pos, sub.expr), span, },
            atomic_window: None,
          })
        }
        Not => {
          let sub = match
            self.lower_expr(inner, frame, transforms, child_mode(mode), ctx) {
            Ok(l) => l
            Err(e) => return Err(e)
          }
          Ok({
            expr: { kind: Unary(Not, sub.expr), span, },
            atomic_window: None,
          })
        }
      }
    Binary(op, lhs, rhs) => {
      let c_mode = child_mode(mode)
      match op {
        RegexSearch => {
          let l = match self.lower_expr(lhs, frame, transforms, c_mode, ctx) {
            Ok(v) => v.expr
            Err(e) => return Err(e)
          }
          let r = match self.lower_expr(rhs, frame, transforms, c_mode, ctx) {
            Ok(v) => v.expr
            Err(e) => return Err(e)
          }
          Ok({
            expr: { kind: BuiltinCall("std.regex", [l, r]), span, },
            atomic_window: None,
          })
        }
        In => {
          // Canonical RQ argument order for `std.in` is `[value, container]` so that
          // `x in 1..10` and `x | in 1..10` produce identical `BuiltinCall("std.in", [x, Range(1, 10)])`.
          let val = match self.lower_expr(lhs, frame, transforms, c_mode, ctx) {
            Ok(v) => v.expr
            Err(e) => return Err(e)
          }
          let container = match
            self.lower_in_container(rhs, frame, transforms, c_mode, ctx) {
            Ok(c) => c
            Err(e) => return Err(e)
          }
          Ok({
            expr: { kind: BuiltinCall("std.in", [val, container]), span, },
            atomic_window: None,
          })
        }
        _ => {
          let l = match self.lower_expr(lhs, frame, transforms, c_mode, ctx) {
            Ok(v) => v.expr
            Err(e) => return Err(e)
          }
          let r = match self.lower_expr(rhs, frame, transforms, c_mode, ctx) {
            Ok(v) => v.expr
            Err(e) => return Err(e)
          }
          Ok({ expr: { kind: Binary(op, l, r), span, }, atomic_window: None, })
        }
      }
    }
    Range(start_opt, end_opt) => {
      let c_mode = child_mode(mode)
      let s = match start_opt {
        Some(se) =>
          match self.lower_expr(se, frame, transforms, c_mode, ctx) {
            Ok(v) => Some(v.expr)
            Err(e) => return Err(e)
          }
        None => None
      }
      let e = match end_opt {
        Some(ee) =>
          match self.lower_expr(ee, frame, transforms, c_mode, ctx) {
            Ok(v) => Some(v.expr)
            Err(e) => return Err(e)
          }
        None => None
      }
      Ok({ expr: { kind: Range(s, e), span, }, atomic_window: None, })
    }
    Array(items) => {
      let c_mode = child_mode(mode)
      let out : Array[@rq.Expr] = []
      for item in items {
        let lowered = match
          self.lower_expr(item, frame, transforms, c_mode, ctx) {
          Ok(v) => v.expr
          Err(e) => return Err(e)
        }
        out.push(lowered)
      }
      Ok({ expr: { kind: Array(out), span, }, atomic_window: None, })
    }
    FString(items) => {
      let parts = match
        self.lower_interp_items(
          items,
          frame,
          transforms,
          child_mode(mode),
          ctx,
          false,
        ) {
        Ok(p) => p
        Err(e) => return Err(e)
      }
      Ok({ expr: { kind: FString(parts), span, }, atomic_window: None, })
    }
    SString(items) => {
      let parts = match
        self.lower_interp_items(
          items,
          frame,
          transforms,
          child_mode(mode),
          ctx,
          true,
        ) {
        Ok(p) => p
        Err(e) => return Err(e)
      }
      Ok({ expr: { kind: SString(parts), span, }, atomic_window: None, })
    }
    Case(branches) => {
      let c_mode = child_mode(mode)
      let n = branches.length()
      let has_else = if n > 0 {
        match strip_parens(branches[n - 1].condition).kind {
          Literal(Bool(true)) => true
          _ => false
        }
      } else {
        false
      }
      let limit = if has_else { n - 1 } else { n }
      let lowered_branches : Array[(@rq.Expr, @rq.Expr)] = []
      for i in 0..<limit {
        let b = branches[i]
        let cond = match
          self.lower_expr(b.condition, frame, transforms, c_mode, ctx) {
          Ok(v) => v.expr
          Err(e) => return Err(e)
        }
        let val = match
          self.lower_expr(b.value, frame, transforms, c_mode, ctx) {
          Ok(v) => v.expr
          Err(e) => return Err(e)
        }
        lowered_branches.push((cond, val))
      }
      let otherwise : @rq.Expr? = if has_else {
        match
          self.lower_expr(branches[n - 1].value, frame, transforms, c_mode, ctx) {
          Ok(v) => Some(v.expr)
          Err(e) => return Err(e)
        }
      } else {
        None
      }
      Ok({
        expr: { kind: Case(lowered_branches, otherwise), span, },
        atomic_window: None,
      })
    }
    FuncCall(callee, args, named_args) => {
      let bound_args : Array[BoundExpr] = []
      for a in args {
        bound_args.push({
          expr: a,
          env: ctx.env,
          active_calls: ctx.active_calls,
          active_vars: ctx.active_vars,
        })
      }
      self.lower_call(
        callee, bound_args, named_args, frame, transforms, mode, ctx, span,
      )
    }
    Pipeline(stages) =>
      self.lower_scalar_pipeline(stages, frame, transforms, mode, ctx, span)
    Tuple(_) =>
      Err(
        SemanticError::new(
          InvalidArgument,
          "tuple `{...}` cannot be used as a scalar expression",
          span,
        ),
      )
    Assign(_, _) =>
      Err(
        SemanticError::new(
          InvalidArgument,
          "assignment `=` is not allowed inside a scalar expression",
          span,
        ),
      )
    Func(_, _, _, _) =>
      Err(
        SemanticError::new(
          InvalidArgument,
          "unapplied function value cannot be used as a scalar expression",
          span,
        ),
      )
    Paren(_) =>
      // Unreachable after `strip_parens`, kept for exhaustiveness.
      Err(
        SemanticError::new(
          InvalidArgument,
          "unexpected parenthesized expression",
          span,
        ),
      )
  }
}

///|
fn Resolver::lower_interp_items(
  self : Resolver,
  items : Array[@syntax.InterpolateItem],
  frame : Frame,
  transforms : Array[@rq.Transform],
  mode : ExprMode,
  ctx : EvalCtx,
  is_sstring : Bool,
) -> Result[Array[@rq.InterpolatePart], SemanticError] {
  // Inside `s"..."` within `aggregate`, allow direct column references (e.g. `s"COUNT(DISTINCT {user_id})"`).
  let item_mode = match (is_sstring, mode) {
    (true, Aggregate(_)) => InsideAggregate
    _ => mode
  }
  let out : Array[@rq.InterpolatePart] = []
  for item in items {
    match item {
      Literal(s) => out.push(Literal(s))
      Expr(e, fmt) => {
        let lowered = match
          self.lower_expr(e, frame, transforms, item_mode, ctx) {
          Ok(v) => v.expr
          Err(err) => return Err(err)
        }
        out.push(Expr(lowered, fmt))
      }
    }
  }
  Ok(out)
}

///|
/// Expand `==col` inside a `join` condition into `this.col == that.col`.
fn Resolver::lower_join_self_eq(
  self : Resolver,
  inner : @syntax.Expr,
  left : Frame,
  right : Frame,
  ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[LoweredExpr, SemanticError] {
  let inner_u = strip_parens(inner)
  let col_name : String = match inner_u.kind {
    Ident([name]) if name != "*" =>
      // If `name` is a function parameter thunk pointing to a column ident, unwrap it.
      match ctx.env.lookup([name]) {
        Some(Param(bound)) =>
          match strip_parens(bound.expr).kind {
            Ident([n]) if n != "*" => n
            _ =>
              return Err(
                SemanticError::new(
                  InvalidJoinSelfEq,
                  "`==` shorthand requires a simple column name",
                  inner.span,
                ),
              )
          }
        _ => name
      }
    _ =>
      return Err(
        SemanticError::new(
          InvalidJoinSelfEq,
          "`==` shorthand requires a simple column name such as `==dept_id`",
          inner.span,
        ),
      )
  }
  let left_cid = match
    self.resolve_frame_lookup(left.lookup_unqualified(col_name), col_name, span) {
    Ok(c) => c
    Err(e) => return Err(e)
  }
  let right_cid = match
    self.resolve_frame_lookup(
      right.lookup_unqualified(col_name),
      col_name,
      span,
    ) {
    Ok(c) => c
    Err(e) => return Err(e)
  }
  Ok({
    expr: {
      kind: Binary(Eq, { kind: ColumnRef(left_cid), span, }, {
        kind: ColumnRef(right_cid),
        span,
      }),
      span,
    },
    atomic_window: None,
  })
}

///|
fn Resolver::resolve_frame_lookup(
  self : Resolver,
  lookup : FrameLookup,
  display_name : String,
  span : @syntax.Span,
) -> Result[Int32, SemanticError] {
  match lookup {
    FoundSingle(cid, _, _) => Ok(self.open_group_keys.get(cid).unwrap_or(cid))
    FoundWildcard(tid, tref_id, wc_cid, _) => {
      // Extract bare column name from possibly qualified `display_name`.
      let col_only = last_segment(display_name)
      match
        self.materialize_wildcard_column(tid, tref_id, wc_cid, col_only, span) {
        Ok(cid) => {
          if self.derive_wildcard_refs is Some(refs) {
            refs.set(cid, true)
          }
          Ok(cid)
        }
        Err(e) => Err(e)
      }
    }
    Ambiguous(msg) => Err(SemanticError::new(AmbiguousColumn, msg, span))
    NotFound =>
      Err(
        SemanticError::new(
          UndefinedIdent,
          "undefined column or identifier `\{display_name}`",
          span,
        ),
      )
  }
}

///|
fn last_segment(qualified : String) -> String {
  let chars : Array[Char] = []
  for ch in qualified {
    chars.push(ch)
  }
  let mut dot_idx : Int32 = -1
  for i in 0..<chars.length() {
    if chars[i] == '.' {
      dot_idx = i
    }
  }
  if dot_idx < 0 {
    return qualified
  }
  let sb = StringBuilder()
  for i in (dot_idx + 1)..<chars.length() {
    sb.write_char(chars[i])
  }
  sb.to_string()
}

///|
fn Resolver::check_aggregate_column(
  self : Resolver,
  cid : Int32,
  mode : ExprMode,
  display_name : String,
  span : @syntax.Span,
) -> Result[Unit, SemanticError] {
  let _ = self
  match mode {
    Aggregate(partition_cids) =>
      if !partition_cids.contains(cid) {
        return Err(
          SemanticError::new(
            NonAggregatedColumn,
            "column `\{display_name}` must be aggregated or listed in `group`",
            span,
            hint="wrap `\{display_name}` in an aggregate function such as `sum`, `average`, `min`, `max`, or add it to `group`",
          ),
        )
      }
    _ => ()
  }
  Ok(())
}

///|
fn Resolver::eval_bound_arg(
  self : Resolver,
  bound : BoundExpr,
  frame : Frame,
  transforms : Array[@rq.Transform],
  mode : ExprMode,
  span : @syntax.Span,
) -> Result[LoweredExpr, SemanticError] {
  match self.step(span) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  match self.enter_eval_depth(span) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let bound_ctx : EvalCtx = {
    env: bound.env,
    active_calls: bound.active_calls,
    active_vars: bound.active_vars,
  }
  let res = self.lower_expr(bound.expr, frame, transforms, mode, bound_ctx)
  self.leave_eval_depth()
  res
}

///|
fn Resolver::eval_scalar_var(
  self : Resolver,
  bid : Int32,
  vname : String,
  vexpr : @syntax.Expr,
  vkind : @syntax.VarKind,
  venv : Env,
  frame : Frame,
  transforms : Array[@rq.Transform],
  mode : ExprMode,
  ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[LoweredExpr, SemanticError] {
  let mut cur_bid = bid
  let mut cur_vname = vname
  let mut cur_vexpr = vexpr
  let mut cur_vkind = vkind
  let mut cur_venv = venv
  let mut cur_span = span
  let cur_vars = ctx.active_vars.copy()
  while true {
    if cur_vkind == Into {
      return Err(
        SemanticError::new(
          InvalidArgument,
          "relation `\{cur_vname}` (defined with `into`) cannot be used as a scalar expression",
          cur_span,
        ),
      )
    }
    if cur_vars.contains(cur_bid) {
      return Err(
        SemanticError::new(
          RecursionDetected,
          "cyclic variable reference detected for `\{cur_vname}`",
          cur_span,
        ),
      )
    }
    match self.step(cur_span) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
    cur_vars.push(cur_bid)
    let u = strip_parens(cur_vexpr)
    match u.kind {
      Ident(parts) => {
        // Pure variable alias chain (`let a = b; let b = c; ...`): unwrap iteratively
        // in O(1) stack depth while matching `lower_ident` scoping precedence:
        // - Single-segment: defer `*`/`this`/`that`, `Param`, and explicit `Single` frame/join columns.
        // - Multi-segment: defer `this.*`/`that.*` exclusively to relation scope (never `module this`/`that`).
        let can_follow_lexical_var = if parts.is_empty() {
          false
        } else if parts.length() == 1 {
          let single = parts[0]
          if single == "*" || single == "this" || single == "that" {
            false
          } else {
            let is_param = cur_venv.lookup(parts) is Some(Param(_))
            let single_lookup : FrameLookup = match mode {
              PureScalar => NotFound
              Join(left, right) => lookup_join_single(left, right, single)
              _ =>
                self.lookup_derive_input(
                  frame,
                  single,
                  frame.find_single(single),
                )
            }
            !is_param && single_lookup is NotFound
          }
        } else {
          parts[0] != "this" && parts[0] != "that"
        }
        if can_follow_lexical_var {
          match self.resolve_env_lookup(cur_venv, parts, u.span) {
            Ok(Some(User(Var(nbid, nvname, nvexpr, nvkind, nvenv, _)))) => {
              cur_bid = nbid
              cur_vname = nvname
              cur_vexpr = nvexpr
              cur_vkind = nvkind
              cur_venv = nvenv
              cur_span = u.span
              continue
            }
            Err(e) => return Err(e)
            _ => break
          }
        }
        break
      }
      _ => break
    }
  }
  let var_ctx : EvalCtx = {
    env: cur_venv,
    active_calls: ctx.active_calls,
    active_vars: cur_vars,
  }
  self.lower_expr(cur_vexpr, frame, transforms, mode, var_ctx)
}

///|
/// Resolve an identifier path in expression position following PRQL scoping rules:
/// 1. Local function parameter (`Param`)
/// 2. Qualified `this.col` / `that.col` / module binding / `alias.col`
/// 3. Explicit `Single` column in `Frame`
/// 4. Scalar `let` binding in `Env`
/// 5. `All` wildcard materialization in `Frame`
fn Resolver::lower_ident(
  self : Resolver,
  parts : Array[String],
  frame : Frame,
  transforms : Array[@rq.Transform],
  mode : ExprMode,
  ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[LoweredExpr, SemanticError] {
  if parts.is_empty() {
    return Err(SemanticError::new(UndefinedIdent, "empty identifier", span))
  }
  let display = join_parts(parts)
  if parts.length() == 1 {
    let name = parts[0]
    if name == "*" {
      return Err(
        SemanticError::new(
          InvalidArgument,
          "wildcard `*` cannot be used in a scalar expression",
          span,
        ),
      )
    }
    if name == "this" || name == "that" {
      return Err(
        SemanticError::new(
          InvalidArgument,
          "`\{name}` refers to a relation, not a scalar column",
          span,
          hint="qualify a column like `\{name}.col`, or parenthesize calls like `(rank this) <= 3`",
        ),
      )
    }
    // 1. Local function parameter takes top precedence.
    match ctx.env.lookup([name]) {
      Some(Param(arg)) =>
        return self.eval_bound_arg(arg, frame, transforms, mode, span)
      _ => ()
    }
    // 2. Explicit `Single` column in current frame (or join frames).
    let single_lookup : FrameLookup = match mode {
      PureScalar => NotFound
      Join(left, right) => lookup_join_single(left, right, name)
      _ => self.lookup_derive_input(frame, name, frame.find_single(name))
    }
    match single_lookup {
      FoundSingle(cid, _, _) => {
        let cid = self.open_group_keys.get(cid).unwrap_or(cid)
        match self.check_aggregate_column(cid, mode, display, span) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
        return Ok({
          expr: { kind: ColumnRef(cid), span, },
          atomic_window: None,
        })
      }
      Ambiguous(msg) =>
        return Err(SemanticError::new(AmbiguousColumn, msg, span))
      _ => ()
    }
    // 3. Lexical scalar `let`, `import`, or `type` binding (checked before `All` wildcard
    // so `let tax = 0.1`, `type MyInt = int`, and broken imports never fall through to `t.*`).
    match self.resolve_env_lookup(ctx.env, [name], span) {
      Ok(Some(User(Var(bid, vname, vexpr, vkind, venv, _)))) =>
        return self.eval_scalar_var(
          bid, vname, vexpr, vkind, venv, frame, transforms, mode, ctx, span,
        )
      Ok(Some(User(Func(_, fname, _, _, _, _, _)))) =>
        return Err(
          SemanticError::new(
            InvalidArity,
            "function `\{fname}` requires arguments",
            span,
          ),
        )
      Ok(Some(User(CurrentRelation))) =>
        return Err(
          SemanticError::new(
            InvalidArgument,
            "relation parameter `\{name}` cannot be used as a scalar value",
            span,
          ),
        )
      Ok(Some(User(TypeDef(_, tname, _, _, _)))) =>
        return Err(
          SemanticError::new(
            InvalidArgument,
            "type `\{tname}` cannot be used as a value",
            span,
          ),
        )
      Ok(Some(StdType(_))) =>
        return Err(
          SemanticError::new(
            InvalidArgument,
            "type `\{display}` cannot be used as a value",
            span,
          ),
        )
      Ok(Some(StdBuiltin(spec))) =>
        if spec.min_args == 0 && spec.max_args == Some(0) {
          return Ok({
            expr: { kind: BuiltinCall(spec.canonical, []), span, },
            atomic_window: None,
          })
        } else {
          return Err(
            SemanticError::new(
              InvalidArity,
              "function `\{spec.canonical}` requires arguments",
              span,
            ),
          )
        }
      Ok(Some(StdCast)) =>
        return Err(
          SemanticError::new(InvalidArity, "`as` requires arguments", span),
        )
      Ok(Some(StdTransform(tname))) =>
        return Err(
          SemanticError::new(
            InvalidArgument,
            "transform `\{tname}` cannot be used as a scalar value",
            span,
          ),
        )
      Ok(Some(Module(_))) | Ok(Some(StdModule(_))) =>
        return Err(
          SemanticError::new(
            InvalidArgument,
            "module `\{display}` cannot be used as a scalar value",
            span,
          ),
        )
      Err(e) => return Err(e)
      _ => ()
    }
    // 4. `All` wildcard materialization.
    let wc_lookup : FrameLookup = match mode {
      PureScalar => NotFound
      Join(left, right) => lookup_join_wildcard(left, right, name)
      _ => frame.find_unqualified_wildcard(name)
    }
    let cid = match self.resolve_frame_lookup(wc_lookup, name, span) {
      Ok(c) => c
      Err(e) => return Err(e)
    }
    match self.check_aggregate_column(cid, mode, display, span) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
    return Ok({ expr: { kind: ColumnRef(cid), span, }, atomic_window: None, })
  }
  // Multi-segment identifier (`a.b` or `mod.sub.val`).
  // Check `module` / `import` bindings first (unless explicitly `this.*` or `that.*`).
  if parts[0] != "this" && parts[0] != "that" {
    match self.resolve_env_lookup(ctx.env, parts, span) {
      Ok(Some(User(Var(bid, vname, vexpr, vkind, venv, _)))) =>
        return self.eval_scalar_var(
          bid, vname, vexpr, vkind, venv, frame, transforms, mode, ctx, span,
        )
      Ok(Some(User(Func(_, fname, _, _, _, _, _)))) =>
        return Err(
          SemanticError::new(
            InvalidArity,
            "function `\{fname}` requires arguments",
            span,
          ),
        )
      Ok(Some(User(TypeDef(_, tname, _, _, _)))) =>
        return Err(
          SemanticError::new(
            InvalidArgument,
            "type `\{tname}` cannot be used as a value",
            span,
          ),
        )
      Ok(Some(StdType(_))) =>
        return Err(
          SemanticError::new(
            InvalidArgument,
            "type `\{display}` cannot be used as a value",
            span,
          ),
        )
      Ok(Some(StdBuiltin(spec))) =>
        if spec.min_args == 0 && spec.max_args == Some(0) {
          return Ok({
            expr: { kind: BuiltinCall(spec.canonical, []), span, },
            atomic_window: None,
          })
        } else {
          return Err(
            SemanticError::new(
              InvalidArity,
              "function `\{spec.canonical}` requires arguments",
              span,
            ),
          )
        }
      Ok(Some(StdCast)) =>
        return Err(
          SemanticError::new(InvalidArity, "`as` requires arguments", span),
        )
      Ok(Some(StdTransform(tname))) =>
        return Err(
          SemanticError::new(
            InvalidArgument,
            "transform `\{tname}` cannot be used as a scalar value",
            span,
          ),
        )
      Ok(Some(Module(_))) | Ok(Some(StdModule(_))) =>
        return Err(
          SemanticError::new(
            InvalidArgument,
            "module `\{display}` cannot be used as a scalar value",
            span,
          ),
        )
      Err(e) => return Err(e)
      _ => ()
    }
    match lookup_builtin(parts) {
      Some(spec) if spec.min_args == 0 && spec.max_args == Some(0) =>
        return Ok({
          expr: { kind: BuiltinCall(spec.canonical, []), span, },
          atomic_window: None,
        })
      _ => ()
    }
  }
  if parts.length() != 2 {
    return Err(
      SemanticError::new(
        UndefinedIdent,
        "undefined qualified identifier `\{display}`",
        span,
      ),
    )
  }
  let alias_name = parts[0]
  let col_name = parts[1]
  if col_name == "*" {
    return Err(
      SemanticError::new(
        InvalidArgument,
        "wildcard `\{display}` cannot be used in a scalar expression",
        span,
      ),
    )
  }
  let lookup : FrameLookup = match mode {
    PureScalar => NotFound
    Join(left, right) =>
      lookup_join_qualified(left, right, alias_name, col_name)
    _ =>
      if alias_name == "this" {
        self.lookup_derive_input(
          frame,
          col_name,
          frame.lookup_unqualified(col_name),
        )
      } else {
        frame.lookup_qualified(alias_name, col_name)
      }
  }
  let cid = match self.resolve_frame_lookup(lookup, display, span) {
    Ok(c) => c
    Err(e) => return Err(e)
  }
  match self.check_aggregate_column(cid, mode, display, span) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  Ok({ expr: { kind: ColumnRef(cid), span, }, atomic_window: None, })
}

///|
/// Lower an inline scalar pipeline `a | f | g` right-associatively:
/// calls the final stage `stages[last]` with the prefix `stages[0..<last]` packed as
/// a single lazy `BoundExpr` thunk in the final positional argument slot, eliminating
/// duplicate evaluation and orphan window `Compute` transforms.
fn Resolver::lower_scalar_pipeline(
  self : Resolver,
  stages : Array[@syntax.Expr],
  frame : Frame,
  transforms : Array[@rq.Transform],
  mode : ExprMode,
  ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[LoweredExpr, SemanticError] {
  if stages.is_empty() {
    return Err(
      SemanticError::new(InvalidTransform, "empty scalar pipeline", span),
    )
  }
  if stages.length() == 1 {
    return self.lower_expr(stages[0], frame, transforms, mode, ctx)
  }
  match self.step(span) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let last_idx = stages.length() - 1
  let stage_u = strip_parens(stages[last_idx])
  let (callee, raw_args, named_args) : (
    @syntax.Expr,
    Array[@syntax.Expr],
    Array[@syntax.NamedArg],
  ) = match stage_u.kind {
    FuncCall(c, a, na) => (c, a, na)
    Ident(_) | Func(_, _, _, _) => (stage_u, [], [])
    _ =>
      return Err(
        SemanticError::new(
          InvalidTransform,
          "invalid stage in scalar pipeline; expected a function or `std.*` call",
          stage_u.span,
        ),
      )
  }
  let call_args : Array[BoundExpr] = []
  for a in raw_args {
    call_args.push({
      expr: a,
      env: ctx.env,
      active_calls: ctx.active_calls,
      active_vars: ctx.active_vars,
    })
  }
  let prefix_expr : @syntax.Expr = if last_idx == 1 {
    stages[0]
  } else {
    let prefix_stages : Array[@syntax.Expr] = []
    for j in 0..<last_idx {
      prefix_stages.push(stages[j])
    }
    {
      kind: Pipeline(prefix_stages),
      span: stages[0].span.merge(stages[last_idx - 1].span),
    }
  }
  call_args.push({
    expr: prefix_expr,
    env: ctx.env,
    active_calls: ctx.active_calls,
    active_vars: ctx.active_vars,
  })
  self.lower_call(
    callee,
    call_args,
    named_args,
    frame,
    transforms,
    mode,
    ctx,
    stage_u.span,
  )
}

///|
/// Lower a scalar/window/aggregate call (`FuncCall`, user function, partial application,
/// `as` cast, or `std.*` builtin).
fn Resolver::lower_call(
  self : Resolver,
  callee : @syntax.Expr,
  args : Array[BoundExpr],
  named_args : Array[@syntax.NamedArg],
  frame : Frame,
  transforms : Array[@rq.Transform],
  mode : ExprMode,
  ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[LoweredExpr, SemanticError] {
  let (callee_u, callee_ctx) = match self.unwrap_syntax_arg(callee, ctx) {
    Ok(pair) => pair
    Err(e) => return Err(e)
  }
  let shadow : StaticFrameShadow = match mode {
    PureScalar => NoShadow
    Join(left, right) => JoinFrames(left, right)
    _ => SingleFrame(frame)
  }
  match callee_u.kind {
    Func(pos_p, named_p, ret_ty, body) =>
      self.call_user_func_scalar(
        -1,
        "<lambda>",
        pos_p,
        named_p,
        ret_ty,
        body,
        callee_ctx.env,
        callee_ctx.env,
        args,
        named_args,
        frame,
        transforms,
        mode,
        ctx,
        span,
      )
    FuncCall(_, _, _) =>
      match self.resolve_callable(callee_u, callee_ctx, shadow) {
        Ok(
          Some(
            UserClosure(
              bid,
              fname,
              decl_env,
              bound_env,
              pos_p,
              named_p,
              ret_ty,
              body,
            ),
          ),
        ) =>
          self.call_user_func_scalar(
            bid, fname, pos_p, named_p, ret_ty, body, decl_env, bound_env, args,
            named_args, frame, transforms, mode, ctx, span,
          )
        Ok(Some(StdBuiltinPartial(spec, prev_bound))) => {
          let merged = prev_bound.copy()
          for a in args {
            merged.push(a)
          }
          self.lower_builtin_call(
            spec, merged, named_args, frame, transforms, mode, ctx, span,
          )
        }
        Ok(Some(StdCastPartial(prev_bound))) => {
          let merged = prev_bound.copy()
          for a in args {
            merged.push(a)
          }
          self.lower_cast_call(
            merged, named_args, frame, transforms, mode, ctx, span,
          )
        }
        Ok(Some(StdTransformPartial(tname, _, _))) =>
          Err(
            SemanticError::new(
              InvalidTransform,
              "relational transform `\{tname}` cannot be called in scalar context",
              callee_u.span,
            ),
          )
        Ok(None) =>
          Err(
            SemanticError::new(
              InvalidTransform,
              "expression is not callable",
              callee_u.span,
            ),
          )
        Err(e) => Err(e)
      }
    Ident(parts) => {
      // 1. User-defined function, partially-applied `let`, imported `std.*` builtin/cast, or lexical binding.
      match self.resolve_env_lookup(callee_ctx.env, parts, callee_u.span) {
        Ok(Some(User(Func(bid, fname, pos_p, named_p, ret_ty, body, fenv)))) =>
          return self.call_user_func_scalar(
            bid, fname, pos_p, named_p, ret_ty, body, fenv, fenv, args, named_args,
            frame, transforms, mode, ctx, span,
          )
        Ok(Some(User(Var(_, _, _, Let, _, _)))) =>
          match self.resolve_callable(callee_u, callee_ctx, shadow) {
            Ok(
              Some(
                UserClosure(
                  bid,
                  fname,
                  decl_env,
                  bound_env,
                  pos_p,
                  named_p,
                  ret_ty,
                  body,
                ),
              ),
            ) =>
              return self.call_user_func_scalar(
                bid, fname, pos_p, named_p, ret_ty, body, decl_env, bound_env, args,
                named_args, frame, transforms, mode, ctx, span,
              )
            Ok(Some(StdBuiltinPartial(spec, prev_bound))) => {
              let merged = prev_bound.copy()
              for a in args {
                merged.push(a)
              }
              return self.lower_builtin_call(
                spec, merged, named_args, frame, transforms, mode, ctx, span,
              )
            }
            Ok(Some(StdCastPartial(prev_bound))) => {
              let merged = prev_bound.copy()
              for a in args {
                merged.push(a)
              }
              return self.lower_cast_call(
                merged, named_args, frame, transforms, mode, ctx, span,
              )
            }
            Ok(Some(StdTransformPartial(tname, _, _))) =>
              return Err(
                SemanticError::new(
                  InvalidTransform,
                  "relational transform `\{tname}` cannot be called in scalar context",
                  callee_u.span,
                ),
              )
            Ok(None) =>
              return Err(
                SemanticError::new(
                  InvalidTransform,
                  "binding `\{join_parts(parts)}` is not callable",
                  callee_u.span,
                ),
              )
            Err(e) => return Err(e)
          }
        Ok(Some(StdCast)) =>
          return self.lower_cast_call(
            args, named_args, frame, transforms, mode, ctx, span,
          )
        Ok(Some(StdBuiltin(spec))) =>
          return self.lower_builtin_call(
            spec, args, named_args, frame, transforms, mode, ctx, span,
          )
        Ok(Some(User(TypeDef(_, tname, _, _, _)))) =>
          return Err(
            SemanticError::new(
              InvalidArgument,
              "type `\{tname}` is not callable",
              callee_u.span,
            ),
          )
        Ok(Some(StdType(_))) =>
          return Err(
            SemanticError::new(
              InvalidArgument,
              "type `\{join_parts(parts)}` is not callable",
              callee_u.span,
            ),
          )
        Ok(Some(StdTransform(tname))) =>
          return Err(
            SemanticError::new(
              InvalidTransform,
              "relational transform `\{tname}` cannot be called in scalar context",
              callee_u.span,
            ),
          )
        Ok(Some(Module(_))) | Ok(Some(StdModule(_))) =>
          return Err(
            SemanticError::new(
              InvalidTransform,
              "module `\{join_parts(parts)}` is not callable",
              callee_u.span,
            ),
          )
        Err(e) => return Err(e)
        Ok(Some(_)) | Ok(None) => ()
      }
      // 2. Type cast `as` / `std.as`.
      if is_cast_ident(parts) {
        return self.lower_cast_call(
          args, named_args, frame, transforms, mode, ctx, span,
        )
      }
      // 3. Built-in `std.*` function.
      match lookup_builtin(parts) {
        Some(spec) =>
          self.lower_builtin_call(
            spec, args, named_args, frame, transforms, mode, ctx, span,
          )
        None =>
          Err(
            SemanticError::new(
              UndefinedIdent,
              "unknown function `\{join_parts(parts)}`",
              callee_u.span,
            ),
          )
      }
    }
    _ =>
      Err(
        SemanticError::new(
          InvalidTransform,
          "expression is not callable",
          callee_u.span,
        ),
      )
  }
}

///|
/// Invoke a user-defined function in scalar / expression position.
fn Resolver::call_user_func_scalar(
  self : Resolver,
  bid : Int32,
  fname : String,
  pos_params : Array[@syntax.FuncParam],
  named_params : Array[@syntax.FuncParam],
  return_ty : String?,
  body : @syntax.Expr,
  decl_env : Env,
  bound_env : Env,
  args : Array[BoundExpr],
  named_args : Array[@syntax.NamedArg],
  frame : Frame,
  transforms : Array[@rq.Transform],
  mode : ExprMode,
  caller_ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[LoweredExpr, SemanticError] {
  match self.step(span) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  if bid >= 0 && caller_ctx.active_calls.contains(bid) {
    return Err(
      SemanticError::new(
        RecursionDetected,
        "recursive call detected for function `\{fname}`",
        span,
      ),
    )
  }
  match self.enter_call(span) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let res = self.call_user_func_scalar_body(
    bid, fname, pos_params, named_params, return_ty, body, decl_env, bound_env, args,
    named_args, frame, transforms, mode, caller_ctx, span,
  )
  self.leave_call()
  res
}

///|
fn Resolver::call_user_func_scalar_body(
  self : Resolver,
  bid : Int32,
  fname : String,
  pos_params : Array[@syntax.FuncParam],
  named_params : Array[@syntax.FuncParam],
  return_ty : String?,
  body : @syntax.Expr,
  decl_env : Env,
  bound_env : Env,
  args : Array[BoundExpr],
  named_args : Array[@syntax.NamedArg],
  frame : Frame,
  transforms : Array[@rq.Transform],
  mode : ExprMode,
  caller_ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[LoweredExpr, SemanticError] {
  if args.length() != pos_params.length() {
    return Err(
      SemanticError::new(
        InvalidArity,
        "function `\{fname}` expects \{pos_params.length()} positional argument(s), got \{args.length()}",
        span,
      ),
    )
  }
  let child_env = Env::new(Some(bound_env))
  for i in 0..<pos_params.length() {
    child_env.bindings.set(pos_params[i].name, Param(args[i]))
  }
  let provided_named : Map[String, @syntax.Expr] = Map([])
  for na in named_args {
    if provided_named.contains(na.name) {
      return Err(
        SemanticError::new(
          DuplicateNamedArg,
          "duplicate named argument `\{na.name}` in call to `\{fname}`",
          na.span,
        ),
      )
    }
    let mut found = false
    for np in named_params {
      if np.name == na.name {
        found = true
        break
      }
    }
    if !found {
      return Err(
        SemanticError::new(
          UnknownNamedArg,
          "unknown named argument `\{na.name}` in call to `\{fname}`",
          na.span,
        ),
      )
    }
    provided_named.set(na.name, na.value)
  }
  let body_calls = caller_ctx.active_calls.copy()
  if bid >= 0 {
    body_calls.push(bid)
  }
  for np in named_params {
    match provided_named.get(np.name) {
      Some(val_expr) => {
        let thunk : BoundExpr = {
          expr: val_expr,
          env: caller_ctx.env,
          active_calls: caller_ctx.active_calls,
          active_vars: caller_ctx.active_vars,
        }
        child_env.bindings.set(np.name, Param(thunk))
      }
      None =>
        match np.default_value {
          Some(def_expr) => {
            let thunk : BoundExpr = {
              expr: def_expr,
              env: decl_env,
              active_calls: body_calls,
              active_vars: caller_ctx.active_vars,
            }
            child_env.bindings.set(np.name, Param(thunk))
          }
          None =>
            return Err(
              SemanticError::new(
                InvalidArgument,
                "missing default value for named parameter `\{np.name}`",
                np.span,
              ),
            )
        }
    }
  }
  let shadow : StaticFrameShadow = match mode {
    PureScalar => NoShadow
    Join(left, right) => JoinFrames(left, right)
    _ => SingleFrame(frame)
  }
  match
    self.validate_func_param_types(
      fname, pos_params, args, false, named_params, provided_named, caller_ctx, decl_env,
      body_calls, shadow, span,
    ) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let expected_ret = match
    self.validate_func_return_type(fname, return_ty, decl_env, span) {
    Ok(r) => r
    Err(e) => return Err(e)
  }
  let body_ctx : EvalCtx = {
    env: child_env,
    active_calls: body_calls,
    active_vars: caller_ctx.active_vars,
  }
  if self.policy.strict_return_types {
    match expected_ret {
      Some(exp_r) =>
        match
          self.validate_expr_against_expected(
            fname, "return value", return_ty, exp_r, body, body_ctx, shadow,
          ) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
      None => ()
    }
  }
  self.lower_expr(body, frame, transforms, mode, body_ctx)
}

///|
/// Lower `as <type> <expr>` or `<expr> | as <type>` into `@rq.ExprKind::Cast(expr, ty)`.
/// Never resolves the type identifier as a column.
fn Resolver::lower_cast_call(
  self : Resolver,
  args : Array[BoundExpr],
  named_args : Array[@syntax.NamedArg],
  frame : Frame,
  transforms : Array[@rq.Transform],
  mode : ExprMode,
  ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[LoweredExpr, SemanticError] {
  let _ = ctx
  match reject_named_args("as", named_args) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  if args.length() != 2 {
    return Err(
      SemanticError::new(
        InvalidArity,
        "`as` expects 2 arguments (`type` and `value`), got \{args.length()}",
        span,
      ),
    )
  }
  let ty_name = match extract_cast_type_name(args[0], span) {
    Ok(t) => t
    Err(e) => return Err(e)
  }
  let val = match
    self.eval_bound_arg(args[1], frame, transforms, child_mode(mode), span) {
    Ok(v) => v.expr
    Err(e) => return Err(e)
  }
  Ok({ expr: { kind: Cast(val, ty_name), span, }, atomic_window: None, })
}

///|
fn extract_cast_type_name(
  bound : BoundExpr,
  span : @syntax.Span,
) -> Result[String, SemanticError] {
  let u = strip_parens(bound.expr)
  match u.kind {
    Ident([single]) if single != "*" =>
      // Follow parameter thunk if a user function passed the type as a parameter.
      match bound.env.lookup([single]) {
        Some(Param(inner_arg)) => extract_cast_type_name(inner_arg, span)
        _ => Ok(single)
      }
    Ident(parts) if !parts.is_empty() && !parts.contains("*") =>
      Ok(join_parts(parts))
    Literal(String(s)) | Literal(RawString(s)) if !s.trim().is_empty() => Ok(s)
    _ =>
      Err(
        SemanticError::new(
          InvalidArgument,
          "invalid type name in `as` cast; expected a type identifier like `int` or string like `\"varchar(64)\"`",
          u.span,
        ),
      )
  }
}

///|
/// Validate and lower the container operand of `in` / `std.in`.
fn Resolver::lower_in_container(
  self : Resolver,
  container_expr : @syntax.Expr,
  frame : Frame,
  transforms : Array[@rq.Transform],
  mode : ExprMode,
  ctx : EvalCtx,
) -> Result[@rq.Expr, SemanticError] {
  let u = strip_parens(container_expr)
  let lowered : @rq.Expr = match u.kind {
    Tuple(items) => {
      let arr : Array[@rq.Expr] = []
      for it in items {
        let v = match self.lower_expr(it, frame, transforms, mode, ctx) {
          Ok(l) => l.expr
          Err(e) => return Err(e)
        }
        arr.push(v)
      }
      { kind: Array(arr), span: u.span, }
    }
    _ =>
      match self.lower_expr(u, frame, transforms, mode, ctx) {
        Ok(l) => l.expr
        Err(e) => return Err(e)
      }
  }
  validate_in_container(lowered)
}

///|
fn Resolver::lower_in_container_bound(
  self : Resolver,
  bound : BoundExpr,
  frame : Frame,
  transforms : Array[@rq.Transform],
  mode : ExprMode,
  span : @syntax.Span,
) -> Result[@rq.Expr, SemanticError] {
  let _ = span
  let bound_ctx : EvalCtx = {
    env: bound.env,
    active_calls: bound.active_calls,
    active_vars: bound.active_vars,
  }
  self.lower_in_container(bound.expr, frame, transforms, mode, bound_ctx)
}

///|
fn validate_in_container(
  container : @rq.Expr,
) -> Result[@rq.Expr, SemanticError] {
  match container.kind {
    Array(items) =>
      if items.is_empty() {
        Err(
          SemanticError::new(
            InvalidArgument,
            "empty array `[]` is not allowed as the right-hand side of `in`",
            container.span,
            hint="provide at least one element or a range such as `1..10`",
          ),
        )
      } else {
        Ok(container)
      }
    Range(None, None) =>
      Err(
        SemanticError::new(
          InvalidArgument,
          "unbounded range `..` is not allowed in `in`",
          container.span,
        ),
      )
    Range(_, _) | Param(_) => Ok(container)
    _ =>
      Err(
        SemanticError::new(
          InvalidArgument,
          "`in` expects a range (`a..b`) or non-empty array (`[...]`) as container",
          container.span,
        ),
      )
  }
}

///|
fn is_bound_relation_placeholder(bound : BoundExpr) -> Bool {
  if is_relation_placeholder(bound.expr) {
    return true
  }
  match strip_parens(bound.expr).kind {
    Ident([single]) =>
      match bound.env.lookup([single]) {
        Some(Param(inner)) => is_bound_relation_placeholder(inner)
        _ => false
      }
    _ => false
  }
}

///|
/// Lower a `std.*` built-in call, enforcing arity, context rules (`Aggregate` vs `Window`
/// vs `Scalar`), `this`/`*` relation placeholders, `lag`/`lead` default offset `1`,
/// `std.in` `[value, container]` normalization, and atomic window `Compute` hoisting.
fn Resolver::lower_builtin_call(
  self : Resolver,
  spec : BuiltinSpec,
  args : Array[BoundExpr],
  named_args : Array[@syntax.NamedArg],
  frame : Frame,
  transforms : Array[@rq.Transform],
  mode : ExprMode,
  ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[LoweredExpr, SemanticError] {
  let _ = ctx
  match reject_named_args(spec.canonical, named_args) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let argc : Int32 = args.length()
  if argc < spec.min_args {
    return Err(
      SemanticError::new(
        InvalidArity,
        "`\{spec.canonical}` expects at least \{spec.min_args} argument(s), got \{argc}",
        span,
      ),
    )
  }
  match spec.max_args {
    Some(max_a) if argc > max_a =>
      return Err(
        SemanticError::new(
          InvalidArity,
          "`\{spec.canonical}` expects at most \{max_a} argument(s), got \{argc}",
          span,
        ),
      )
    _ => ()
  }
  // Special handling for `std.in`: PRQL call syntax is `in <container> <value>` (or `value | in <container>`),
  // normalized to RQ `BuiltinCall("std.in", [value, container])` to match `value in container`.
  if spec.canonical == "std.in" {
    let c_mode = child_mode(mode)
    let container = match
      self.lower_in_container_bound(args[0], frame, transforms, c_mode, span) {
      Ok(c) => c
      Err(e) => return Err(e)
    }
    let val = match
      self.eval_bound_arg(args[1], frame, transforms, c_mode, span) {
      Ok(v) => v.expr
      Err(e) => return Err(e)
    }
    return Ok({
      expr: { kind: BuiltinCall("std.in", [val, container]), span, },
      atomic_window: None,
    })
  }
  match spec.kind {
    Scalar => {
      let c_mode = child_mode(mode)
      let lowered_args : Array[@rq.Expr] = []
      for a in args {
        let v = match self.eval_bound_arg(a, frame, transforms, c_mode, span) {
          Ok(l) => l.expr
          Err(e) => return Err(e)
        }
        lowered_args.push(v)
      }
      Ok({
        expr: { kind: BuiltinCall(spec.canonical, lowered_args), span, },
        atomic_window: None,
      })
    }
    Aggregate =>
      match mode {
        InsideAggregate =>
          Err(
            SemanticError::new(
              NestedAggregation,
              "nested aggregation `\{spec.canonical}` is not allowed inside another aggregate function",
              span,
            ),
          )
        Aggregate(_) => {
          let lowered_args = match
            self.lower_builtin_args_with_placeholder(
              spec,
              args,
              frame,
              transforms,
              InsideAggregate,
              span,
            ) {
            Ok(a) => a
            Err(e) => return Err(e)
          }
          Ok({
            expr: { kind: BuiltinCall(spec.canonical, lowered_args), span, },
            atomic_window: None,
          })
        }
        Row(true, top_level_atomic_ok) => {
          // Aggregate call inside `derive` / `select` / `filter` is automatically
          // promoted to a window computation using current partition, sort, and frame.
          let lowered_args = match
            self.lower_builtin_args_with_placeholder(
              spec,
              args,
              frame,
              transforms,
              Row(true, false),
              span,
            ) {
            Ok(a) => a
            Err(e) => return Err(e)
          }
          self.emit_or_return_atomic_window(
            spec, lowered_args, frame, transforms, top_level_atomic_ok, span,
          )
        }
        Row(false, _) | PureScalar | Join(_, _) =>
          Err(
            SemanticError::new(
              InvalidArgument,
              "aggregate function `\{spec.canonical}` is not allowed in this context",
              span,
            ),
          )
      }
    Window =>
      match mode {
        Row(true, top_level_atomic_ok) => {
          // Allow nested window and promoted aggregate expressions inside
          // `rank` / `rank_dense` / `row_number` arguments per PRQL 0.13.14;
          // the SQL planner handles CTE execution retention vs pruning.
          let arg_mode = Row(true, false)
          let lowered_args = match
            self.lower_builtin_args_with_placeholder(
              spec, args, frame, transforms, arg_mode, span,
            ) {
            Ok(a) => a
            Err(e) => return Err(e)
          }
          // `lag col` / `lead col` defaults offset to `1` -> `[1, col]`.
          let normalized_args : Array[@rq.Expr] = if (
              spec.canonical == "std.lag" || spec.canonical == "std.lead"
            ) &&
            lowered_args.length() == 1 {
            [{ kind: Literal(Int("1")), span, }, lowered_args[0]]
          } else {
            lowered_args
          }
          self.emit_or_return_atomic_window(
            spec, normalized_args, frame, transforms, top_level_atomic_ok, span,
          )
        }
        Aggregate(_) | InsideAggregate =>
          Err(
            SemanticError::new(
              InvalidArgument,
              "window function `\{spec.canonical}` cannot be used inside `aggregate`",
              span,
            ),
          )
        Row(false, _) | PureScalar | Join(_, _) =>
          Err(
            SemanticError::new(
              InvalidArgument,
              "window function `\{spec.canonical}` is not allowed in this context",
              span,
            ),
          )
      }
  }
}

///|
fn Resolver::lower_builtin_args_with_placeholder(
  self : Resolver,
  spec : BuiltinSpec,
  args : Array[BoundExpr],
  frame : Frame,
  transforms : Array[@rq.Transform],
  arg_mode : ExprMode,
  span : @syntax.Span,
) -> Result[Array[@rq.Expr], SemanticError] {
  if spec.accepts_relation_placeholder &&
    args.length() == 1 &&
    is_bound_relation_placeholder(args[0]) {
    return Ok([])
  }
  let lowered : Array[@rq.Expr] = []
  for a in args {
    let v = match self.eval_bound_arg(a, frame, transforms, arg_mode, span) {
      Ok(l) => l.expr
      Err(e) => return Err(e)
    }
    lowered.push(v)
  }
  Ok(lowered)
}

///|
/// Enforce the atomic window `Compute` invariant:
/// - Non-frameable functions (`lag`/`lead`/`rank`/`rank_dense`/`row_number`) force `frame: None`.
/// - At top level of a `Compute` RHS, return `atomic_window: Some(w)` directly.
/// - Inside any compound expression (e.g. `salary - lag 1 salary`, `sum (lag 1 x)`),
///   hoist into an anonymous atomic `Compute(window: Some(w))` and return `ColumnRef(cid)`.
fn Resolver::emit_or_return_atomic_window(
  self : Resolver,
  spec : BuiltinSpec,
  lowered_args : Array[@rq.Expr],
  frame : Frame,
  transforms : Array[@rq.Transform],
  top_level_atomic_ok : Bool,
  span : @syntax.Span,
) -> Result[LoweredExpr, SemanticError] {
  let apply_frame = match spec.canonical {
    "std.first" | "std.last" => self.policy.first_last_explicit_frames
    _ => spec.frameable
  }
  let win_frame : @rq.WindowFrame? = if apply_frame {
    frame.window_frame
  } else {
    None
  }
  let win : @rq.Window = {
    frame: win_frame,
    partition: frame.partition.copy(),
    sort: frame.sort.copy(),
  }
  let call_expr : @rq.Expr = {
    kind: BuiltinCall(spec.canonical, lowered_args),
    span,
  }
  if top_level_atomic_ok {
    return Ok({ expr: call_expr, atomic_window: Some(win), })
  }
  let cid = match self.alloc_column(None, Computed(call_expr, Windowed), span) {
    Ok(c) => c
    Err(e) => return Err(e)
  }
  transforms.push(
    Compute({
      id: cid,
      expr: call_expr,
      window: Some(win),
      is_aggregation: false,
      name: None,
      span,
    }),
  )
  Ok({ expr: { kind: ColumnRef(cid), span, }, atomic_window: None, })
}
