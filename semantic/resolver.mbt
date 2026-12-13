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
    @syntax.Expr,
    Env,
  )
  Param(BoundExpr)
  CurrentRelation
}

///|
/// Active evaluation context tracking lexical environment and cycle-detection stacks.
priv struct EvalCtx {
  env : Env
  active_calls : Array[Int32]
  active_vars : Array[Int32]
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
/// Global semantic resolution state producing a single `@rq.Query`.
priv struct Resolver {
  limits : @rq.CompileLimits
  tables : Array[@rq.TableDecl]
  columns : Array[@rq.ColumnMeta]
  mut next_table_ref_id : Int32
  mut next_binding_id : Int32
  mut call_depth : Int32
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
fn Resolver::new(limits : @rq.CompileLimits) -> Resolver {
  {
    limits,
    tables: [],
    columns: [],
    next_table_ref_id: 0,
    next_binding_id: 0,
    call_depth: 0,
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
/// Resolve a parsed `@syntax.Program` AST into a Relational Query IR.
pub fn resolve_program(
  program : @syntax.Program,
  limits? : @rq.CompileLimits,
) -> Result[@rq.Query, SemanticError] {
  let effective_limits = match limits {
    Some(l) => l
    None => @rq.CompileLimits::default()
  }
  let resolver = Resolver::new(effective_limits)
  resolver.resolve_program_inner(program)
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
      Query(expr) =>
        match self.register_var_def(root_env, "main", expr, Into, stmt.span) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
    }
  }
  let (main_id, query_expr) = match root_env.bindings.get("main") {
    Some(Var(id, _, expr, _, _, _)) => (id, expr)
    Some(Func(_, _, _, _, _, _)) =>
      return Err(
        SemanticError::new(
          InvalidArgument,
          "the `main` declaration must be a relation",
          program.span,
        ),
      )
    Some(_) | None =>
      return Err(
        SemanticError::new(
          MissingQuery,
          "program contains no main query pipeline",
          program.span,
          hint="add a query starting with `from <table>`",
        ),
      )
  }
  let ctx : EvalCtx = {
    env: root_env,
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
          return Err(
            SemanticError::new(
              UnknownTarget,
              "unknown target dialect `\{target_str}`",
              arg.value.span,
              hint="supported targets: sql.generic, sql.sqlite, sql.postgres, sql.mysql, sql.duckdb, sql.clickhouse, sql.bigquery",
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
    (Let, Func(pos_params, named_params, _, body)) => {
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
        Func(bid, name, pos_params, named_params, body, env),
      )
    }
    _ => env.bindings.set(name, Var(bid, name, expr, var_kind, env, span))
  }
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
        match match_piped_from_text_stage(stages[0], stages[1], ctx) {
          Some((named_args, ft_span)) =>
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
          None =>
            match self.resolve_pipeline_start(stages[0], ctx) {
              Ok(s) => (s, 1)
              Err(e) => return Err(e)
            }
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
          // User function in scope takes precedence if defined; otherwise check `from`.
          match ctx.env.lookup(parts) {
            Some(Func(bid, fname, pos_p, named_p, body, fenv)) =>
              return self.call_user_func_relation(
                bid,
                fname,
                pos_p,
                named_p,
                body,
                fenv,
                args,
                named_args,
                None,
                ctx,
                unwrapped.span,
              )
            _ => ()
          }
          match lookup_transform_name(parts) {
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
              return Ok({ transforms: [From(tref)], frame, })
            }
            Some("from_text") =>
              return self.resolve_from_text_pipeline(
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
        Func(pos_p, named_p, _, body) =>
          self.call_user_func_relation(
            -1,
            "<lambda>",
            pos_p,
            named_p,
            body,
            ctx.env,
            args,
            named_args,
            None,
            ctx,
            unwrapped.span,
          )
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
      match ctx.env.lookup(parts) {
        Some(CurrentRelation) =>
          Err(
            SemanticError::new(
              InvalidTransform,
              "internal relation binding used without active pipeline",
              unwrapped.span,
            ),
          )
        Some(Var(bid, "main", _, _, _, _)) if ctx.active_vars.contains(bid) =>
          Err(
            SemanticError::new(
              RecursionDetected,
              "cyclic relation reference to `main`",
              unwrapped.span,
            ),
          )
        Some(Var(_, _, _, _, _, _)) => {
          let (tref, frame) = match
            self.resolve_relation_arg(unwrapped, ctx, false) {
            Ok(pair) => pair
            Err(e) => return Err(e)
          }
          Ok({ transforms: [From(tref)], frame, })
        }
        Some(Param(bound)) => {
          let bound_ctx : EvalCtx = {
            env: bound.env,
            active_calls: bound.active_calls,
            active_vars: bound.active_vars,
          }
          self.resolve_pipeline_state(bound.expr, bound_ctx, None)
        }
        Some(Func(bid, fname, pos_p, named_p, body, fenv)) =>
          self.call_user_func_relation(
            bid,
            fname,
            pos_p,
            named_p,
            body,
            fenv,
            [],
            [],
            None,
            ctx,
            unwrapped.span,
          )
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
      Ok({ transforms: [From(tref)], frame, })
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
      match ctx.env.lookup(parts) {
        Some(Func(bid, fname, pos_p, named_p, body, fenv)) =>
          self.call_user_func_relation(
            bid,
            fname,
            pos_p,
            named_p,
            body,
            fenv,
            [],
            [],
            Some(state),
            ctx,
            unwrapped.span,
          )
        Some(Var(bid, vname, vexpr, Let, venv, _)) => {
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
        Some(Param(bound)) => {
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
        _ =>
          match lookup_transform_name(parts) {
            Some("from") | Some("from_text") =>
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
          // Check user-defined function first.
          match ctx.env.lookup(parts) {
            Some(Func(bid, fname, pos_p, named_p, body, fenv)) =>
              return self.call_user_func_relation(
                bid,
                fname,
                pos_p,
                named_p,
                body,
                fenv,
                args,
                named_args,
                Some(state),
                ctx,
                unwrapped.span,
              )
            _ => ()
          }
          match lookup_transform_name(parts) {
            Some("from") =>
              Err(
                SemanticError::new(
                  InvalidTransform,
                  "`from` is only allowed at the beginning of a pipeline",
                  unwrapped.span,
                ),
              )
            Some("from_text") =>
              Err(
                SemanticError::new(
                  InvalidTransform,
                  "`from_text` is only allowed at the beginning of a pipeline",
                  unwrapped.span,
                ),
              )
            Some("filter") =>
              self.apply_filter(state, args, named_args, ctx, unwrapped.span)
            Some("derive") =>
              self.apply_derive(state, args, named_args, ctx, unwrapped.span)
            Some("select") =>
              self.apply_select(state, args, named_args, ctx, unwrapped.span)
            Some("sort") =>
              self.apply_sort(state, args, named_args, ctx, unwrapped.span)
            Some("take") =>
              self.apply_take(state, args, named_args, ctx, unwrapped.span)
            Some("group") =>
              self.apply_group(state, args, named_args, ctx, unwrapped.span)
            Some("aggregate") =>
              self.apply_aggregate(state, args, named_args, ctx, unwrapped.span)
            Some("window") =>
              self.apply_window(state, args, named_args, ctx, unwrapped.span)
            Some("join") =>
              self.apply_join(state, args, named_args, ctx, unwrapped.span)
            Some("append") =>
              self.apply_set_op(
                state,
                Append,
                args,
                named_args,
                ctx,
                unwrapped.span,
              )
            Some("remove") =>
              self.apply_set_op(
                state,
                Remove,
                args,
                named_args,
                ctx,
                unwrapped.span,
              )
            Some("intersect") =>
              self.apply_set_op(
                state,
                Intersect,
                args,
                named_args,
                ctx,
                unwrapped.span,
              )
            Some("loop") =>
              self.apply_loop(state, args, named_args, ctx, unwrapped.span)
            _ =>
              Err(
                SemanticError::new(
                  InvalidTransform,
                  "unknown pipeline transform `\{join_parts(parts)}`",
                  callee_u.span,
                ),
              )
          }
        }
        Func(pos_p, named_p, _, body) =>
          self.call_user_func_relation(
            -1,
            "<lambda>",
            pos_p,
            named_p,
            body,
            ctx.env,
            args,
            named_args,
            Some(state),
            ctx,
            unwrapped.span,
          )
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
/// Invoke a user-defined function in relational pipeline position.
/// If `piped_state` is `Some(state)`, it is bound to the final positional parameter
/// as `CurrentRelation`.
fn Resolver::call_user_func_relation(
  self : Resolver,
  bid : Int32,
  fname : String,
  pos_params : Array[@syntax.FuncParam],
  named_params : Array[@syntax.FuncParam],
  body : @syntax.Expr,
  closure_env : Env,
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
    bid, fname, pos_params, named_params, body, closure_env, raw_args, raw_named,
    piped_state, caller_ctx, span,
  )
  self.leave_call()
  res
}

///|
/// Built-in PRQL 0.13 parameter type annotations supported by `validate_func_param_types`.
priv enum ExpectedParamType {
  ExpInt
  ExpFloat
  ExpText
  ExpBool
  ExpDate
  ExpTime
  ExpTimestamp
  ExpArray
  ExpRange
  ExpFunc
  ExpRelation
}

///|
/// Statically inferred expression type produced by the pure read-only AST/Env analyzer.
#derive(Eq)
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
  TyFunc
  TyTuple
  TyUnknown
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
    TyFunc => "func"
    TyTuple => "tuple"
    TyUnknown => "unknown"
  }
}

///|
fn parse_expected_param_type(ty_name : String) -> ExpectedParamType? {
  let base : StringView = match ty_name.strip_prefix("std.") {
    Some(rest) => rest
    None => ty_name[:]
  }
  match base {
    "int" => Some(ExpInt)
    "float" => Some(ExpFloat)
    "text" => Some(ExpText)
    "bool" => Some(ExpBool)
    "date" => Some(ExpDate)
    "time" => Some(ExpTime)
    "timestamp" => Some(ExpTimestamp)
    "array" => Some(ExpArray)
    "range" => Some(ExpRange)
    "func" => Some(ExpFunc)
    "relation" => Some(ExpRelation)
    _ => None
  }
}

///|
fn static_type_matches(
  expected : ExpectedParamType,
  actual : StaticExprType,
) -> Bool {
  match (expected, actual) {
    (_, TyUnknown) => true
    (ExpInt, TyInt | TyNull) => true
    (ExpFloat, TyFloat | TyNull) => true
    (ExpText, TyText | TyNull) => true
    (ExpBool, TyBool | TyNull) => true
    (ExpDate, TyDate | TyNull) => true
    (ExpTime, TyTime | TyNull) => true
    (ExpTimestamp, TyTimestamp | TyNull) => true
    (ExpArray, TyArray | TyInlineTable | TyNull) => true
    (ExpRange, TyRange | TyNull) => true
    (ExpFunc, TyFunc | TyNull) => true
    (ExpRelation, TyRelation | TyInlineTable) => true
    _ => false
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
fn is_relation_producer_call(callee : @syntax.Expr, ctx : EvalCtx) -> Bool {
  let callee_u = strip_parens(callee)
  match callee_u.kind {
    Ident(parts) =>
      match ctx.env.lookup(parts) {
        Some(Func(_, _, _, _, _, _)) => false
        _ =>
          match lookup_transform_name(parts) {
            Some("from") | Some("from_text") => true
            _ => false
          }
      }
    _ => false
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
) -> Result[StaticExprType, SemanticError] {
  let u = strip_parens(expr)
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
          match self.infer_static_expr_type(inner, ctx, shadow, visited_vars) {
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
          self.infer_static_expr_type(br.value, ctx, shadow, visited_vars) {
          Ok(t) => t
          Err(e) => return Err(e)
        }
        if ty == TyNull {
          continue
        }
        if ty == TyUnknown {
          return Ok(TyUnknown)
        }
        match common {
          None => common = Some(ty)
          Some(prev) => if prev != ty { return Ok(TyUnknown) }
        }
      }
      match common {
        Some(t) => Ok(t)
        None => Ok(TyNull)
      }
    }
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
            return self.infer_static_expr_type(
              bound.expr,
              bound_ctx,
              shadow,
              visited_vars,
            )
          }
          Some(CurrentRelation) => return Ok(TyRelation)
          _ => ()
        }
        if shadow.shadows_single(parts[0]) {
          return Ok(TyUnknown)
        }
      }
      match ctx.env.lookup(parts) {
        Some(CurrentRelation) => Ok(TyRelation)
        Some(Func(_, _, _, _, _, _)) => Ok(TyFunc)
        Some(Var(bid, _, vexpr, vkind, venv, _)) =>
          if vkind == Into {
            Ok(TyRelation)
          } else if visited_vars.contains(bid) {
            Ok(TyUnknown)
          } else {
            match self.step(u.span) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
            let next_visited = visited_vars.copy()
            next_visited.push(bid)
            let var_ctx : EvalCtx = {
              env: venv,
              active_calls: ctx.active_calls,
              active_vars: ctx.active_vars,
            }
            self.infer_static_expr_type(vexpr, var_ctx, shadow, next_visited)
          }
        _ => Ok(TyUnknown)
      }
    }
    FuncCall(callee, _, _) =>
      if is_relation_producer_call(callee, ctx) {
        Ok(TyRelation)
      } else {
        Ok(TyUnknown)
      }
    Pipeline(stages) =>
      if stages.is_empty() {
        Ok(TyUnknown)
      } else if stages.length() >= 2 &&
        match_piped_from_text_stage(stages[0], stages[1], ctx) is Some(_) {
        Ok(TyRelation)
      } else {
        match
          self.infer_static_expr_type(stages[0], ctx, shadow, visited_vars) {
          Ok(TyRelation | TyInlineTable) => Ok(TyRelation)
          Ok(_) => Ok(TyUnknown)
          Err(e) => Err(e)
        }
      }
    Func(_, _, _, _) => Ok(TyFunc)
    Assign(_, _) | Paren(_) => Ok(TyUnknown)
  }
}

///|
/// Validate a single annotated function parameter against a resolved `StaticExprType`.
fn Resolver::validate_param_static_type(
  self : Resolver,
  fname : String,
  param : @syntax.FuncParam,
  actual : StaticExprType,
  arg_span : @syntax.Span,
) -> Result[Unit, SemanticError] {
  let _ = self
  match param.ty {
    None => Ok(())
    Some(ty_name) =>
      match parse_expected_param_type(ty_name) {
        None =>
          Err(
            SemanticError::new(
              InvalidArgument,
              "function `\{fname}`, param `\{param.name}` has unknown type annotation `\{ty_name}`",
              param.span,
            ),
          )
        Some(expected) =>
          if static_type_matches(expected, actual) {
            Ok(())
          } else {
            Err(
              SemanticError::new(
                InvalidArgument,
                "function `\{fname}`, param `\{param.name}` expected type `\{ty_name}`, but found type `\{actual.as_str()}`",
                arg_span,
              ),
            )
          }
      }
  }
}

///|
/// Validate a single annotated function parameter against an expression thunk
/// (validating unknown type names first, and skipping inference when unannotated).
fn Resolver::validate_param_expr_type(
  self : Resolver,
  fname : String,
  param : @syntax.FuncParam,
  expr : @syntax.Expr,
  ctx : EvalCtx,
  shadow : StaticFrameShadow,
) -> Result[Unit, SemanticError] {
  match param.ty {
    None => Ok(())
    Some(ty_name) => {
      if parse_expected_param_type(ty_name) is None {
        return Err(
          SemanticError::new(
            InvalidArgument,
            "function `\{fname}`, param `\{param.name}` has unknown type annotation `\{ty_name}`",
            param.span,
          ),
        )
      }
      let actual = match self.infer_static_expr_type(expr, ctx, shadow, []) {
        Ok(t) => t
        Err(e) => return Err(e)
      }
      self.validate_param_static_type(fname, param, actual, expr.span)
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
      self.validate_param_static_type(fname, last_param, TyRelation, call_span) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
  }
  for np in named_params {
    match provided_named.get(np.name) {
      Some(val_expr) =>
        match
          self.validate_param_expr_type(fname, np, val_expr, caller_ctx, shadow) {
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
                fname, np, def_expr, def_ctx, shadow,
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
fn Resolver::call_user_func_relation_body(
  self : Resolver,
  bid : Int32,
  fname : String,
  pos_params : Array[@syntax.FuncParam],
  named_params : Array[@syntax.FuncParam],
  body : @syntax.Expr,
  closure_env : Env,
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
  let child_env = Env::new(Some(closure_env))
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
              env: closure_env,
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
      closure_env, body_calls, rel_shadow, span,
    ) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let body_ctx : EvalCtx = {
    env: child_env,
    active_calls: body_calls,
    active_vars: caller_ctx.active_vars,
  }
  // If `piped_state` is present, body either starts with the `CurrentRelation` param
  // (e.g. `rel | filter ...`) or directly lists transforms to apply onto `piped_state`.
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
          let starts_with_current = match first_u.kind {
            Ident(parts) =>
              match child_env.lookup(parts) {
                Some(CurrentRelation) => true
                _ => false
              }
            _ => false
          }
          let mut cur = state
          let idx0 = if starts_with_current { 1 } else { 0 }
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
      let binding = match ctx.env.lookup(parts) {
        // A table reference to the active entry resolves to a database table.
        // This also covers sources referenced through another relation binding.
        Some(Var(bid, "main", _, _, _, _)) if ctx.active_vars.contains(bid) =>
          None
        other => other
      }
      match binding {
        Some(Var(bid, vname, vexpr, _, venv, vspan)) => {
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
        Some(Param(bound)) => {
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
        Some(Func(_, _, _, _, _, _)) =>
          Err(
            SemanticError::new(
              InvalidArgument,
              "function `\{join_parts(parts)}` cannot be used directly as a table without arguments",
              target_expr.span,
            ),
          )
        Some(CurrentRelation) =>
          Err(
            SemanticError::new(
              InvalidTransform,
              "current relation cannot be used inside `from`",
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
        match match_piped_from_text_stage(st[0], st[1], ctx) {
          Some((named_args, ft_span)) => {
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
          None => ()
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
      let is_direct_from_text = match callee_u.kind {
        Ident(parts) =>
          match ctx.env.lookup(parts) {
            Some(Func(_, _, _, _, _, _)) => false
            _ => lookup_transform_name(parts) == Some("from_text")
          }
        _ => false
      }
      if is_direct_from_text {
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
  for pair in items {
    let (item_u, item_ctx) = pair
    let (col_name, rhs) : (String?, @syntax.Expr) = match item_u.kind {
      Assign(name, val) => (Some(name), val)
      _ => (None, item_u)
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
        ) =>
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
  state.frame.partition = group_cids
  state.frame.sort = []
  let next_state = match self.apply_pipeline_stage(state, args[1], ctx) {
    Ok(s) => s
    Err(e) => return Err(e)
  }
  let did_aggregate = next_state.frame.partition != group_cids
  next_state.frame.partition = prev_partition
  if !did_aggregate {
    next_state.frame.sort = prev_sort
    next_state.frame.window_frame = prev_window_frame
    self.restore_group_keys(next_state.frame, input_frame, group_cids)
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
        // Demote any earlier aggregate item with the same alias to anonymous (`None`).
        for i in agg_start_idx..<out_cols.length() {
          match out_cols[i] {
            Single(Some(prev_n), prev_cid, _) if prev_n == n => {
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
  let next_state = match self.apply_pipeline_stage(state, args[0], ctx) {
    Ok(s) => s
    Err(e) => return Err(e)
  }
  next_state.frame.partition = prev_partition
  next_state.frame.sort = prev_sort
  next_state.frame.window_frame = prev_window_frame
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
        let side_expr = match strip_parens(na.value).kind {
          Ident([p]) =>
            match ctx.env.lookup([p]) {
              Some(Param(bound)) => strip_parens(bound.expr)
              _ => strip_parens(na.value)
            }
          _ => strip_parens(na.value)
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
  let bound_ctx : EvalCtx = {
    env: bound.env,
    active_calls: bound.active_calls,
    active_vars: bound.active_vars,
  }
  self.lower_expr(bound.expr, frame, transforms, mode, bound_ctx)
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
  if vkind == Into {
    return Err(
      SemanticError::new(
        InvalidArgument,
        "relation `\{vname}` (defined with `into`) cannot be used as a scalar expression",
        span,
      ),
    )
  }
  if ctx.active_vars.contains(bid) {
    return Err(
      SemanticError::new(
        RecursionDetected,
        "cyclic variable reference detected for `\{vname}`",
        span,
      ),
    )
  }
  match self.step(span) {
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
  self.lower_expr(vexpr, frame, transforms, mode, var_ctx)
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
    // 3. Lexical scalar `let` binding (checked before `All` wildcard so `let tax = 0.1`
    // is never misread as `employees.tax`).
    match ctx.env.lookup([name]) {
      Some(Var(bid, vname, vexpr, vkind, venv, _)) =>
        return self.eval_scalar_var(
          bid, vname, vexpr, vkind, venv, frame, transforms, mode, ctx, span,
        )
      Some(Func(_, fname, _, _, _, _)) =>
        return Err(
          SemanticError::new(
            InvalidArity,
            "function `\{fname}` requires arguments",
            span,
          ),
        )
      Some(CurrentRelation) =>
        return Err(
          SemanticError::new(
            InvalidArgument,
            "relation parameter `\{name}` cannot be used as a scalar value",
            span,
          ),
        )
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
  // Check `module` bindings first (unless explicitly `this.*` or `that.*`).
  if parts[0] != "this" && parts[0] != "that" {
    match ctx.env.lookup(parts) {
      Some(Var(bid, vname, vexpr, vkind, venv, _)) =>
        return self.eval_scalar_var(
          bid, vname, vexpr, vkind, venv, frame, transforms, mode, ctx, span,
        )
      Some(Func(_, fname, _, _, _, _)) =>
        return Err(
          SemanticError::new(
            InvalidArity,
            "function `\{fname}` requires arguments",
            span,
          ),
        )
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
/// Lower a scalar/window/aggregate call (`FuncCall`, user function, `as` cast, or `std.*` builtin).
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
  match callee_u.kind {
    Func(pos_p, named_p, _, body) =>
      self.call_user_func_scalar(
        -1,
        "<lambda>",
        pos_p,
        named_p,
        body,
        callee_ctx.env,
        args,
        named_args,
        frame,
        transforms,
        mode,
        ctx,
        span,
      )
    Ident(parts) => {
      // 1. User-defined function in lexical/module scope.
      match callee_ctx.env.lookup(parts) {
        Some(Func(bid, fname, pos_p, named_p, body, fenv)) =>
          return self.call_user_func_scalar(
            bid, fname, pos_p, named_p, body, fenv, args, named_args, frame, transforms,
            mode, ctx, span,
          )
        _ => ()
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
  body : @syntax.Expr,
  closure_env : Env,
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
    bid, fname, pos_params, named_params, body, closure_env, args, named_args, frame,
    transforms, mode, caller_ctx, span,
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
  body : @syntax.Expr,
  closure_env : Env,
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
  let child_env = Env::new(Some(closure_env))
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
              env: closure_env,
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
      fname, pos_params, args, false, named_params, provided_named, caller_ctx, closure_env,
      body_calls, shadow, span,
    ) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let body_ctx : EvalCtx = {
    env: child_env,
    active_calls: body_calls,
    active_vars: caller_ctx.active_vars,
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
          // Ranking arguments are checked but never evaluated by SQL. Reject
          // nested window and aggregate calls before they can hoist a Compute.
          let arg_mode = match spec.canonical {
            "std.rank" | "std.rank_dense" | "std.row_number" =>
              Row(false, false)
            _ => Row(true, false)
          }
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
  let win_frame : @rq.WindowFrame? = if spec.frameable {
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
