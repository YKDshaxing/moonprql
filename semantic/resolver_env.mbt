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
/// Unified unqualified column resolution driven by field-level binding
/// provenance and certainty.
///
/// Candidates:
/// - explicit `Single` columns with matching name in the visible frame;
/// - distinct unknown-schema wildcard origins from `All` entries, keyed by
///   per-instance origin identities (never by table_ref_id alone).
///
/// A unique explicit binding resolves visible wildcard origins only when its
/// binding provenance records them as resolved (explicit user binding created
/// while those origins were visible, or an exported slot whose internal
/// contract resolved that wildcard group). Pass-through projections keep the
/// original binding unchanged, so ambiguity survives `select {*}` and LET
/// re-rel_export. Schema-free frames with no structured certainty evidence retain
/// the historical explicit-first compatibility precedence.
fn Resolver::lookup_unqualified_columns(
  self : Resolver,
  columns : Array[FrameColumn],
  col_name : String,
) -> FrameLookup {
  let mut single_found : (Int32, String?, String?)? = None
  let mut single_count : Int32 = 0
  for col in columns {
    match col {
      Single(Some(name), cid, alias_name) if name == col_name => {
        single_count += 1
        single_found = Some((cid, Some(name), alias_name))
      }
      _ => ()
    }
  }
  let wc_origins : Array[Int32] = []
  let wc_sources : Array[(Int32, Int32, Int32, String?)] = []
  for col in columns {
    match col {
      All(alias_name, tid, tref_id, wc_cid) => {
        let origin = self.origin_for_wildcard(wc_cid)
        if !wc_origins.contains(origin) {
          wc_origins.push(origin)
          wc_sources.push((tid, tref_id, wc_cid, alias_name))
        }
      }
      Single(_, _, _) => ()
    }
  }
  if single_count > 1 {
    return Ambiguous(
      "column `\{col_name}` is ambiguous; qualify it with a table alias",
    )
  }
  if single_count == 1 {
    match single_found {
      Some((cid, name, alias_name)) => {
        if wc_origins.is_empty() {
          return FoundSingle(cid, name, alias_name)
        }
        let binding = self.binding_for_cid(cid)
        if !self.frame_has_schema_evidence(columns) {
          return FoundSingle(cid, name, alias_name)
        }
        for origin in wc_origins {
          if !binding.resolved_origins.contains(origin) {
            return Ambiguous(
              "column `\{col_name}` is ambiguous; qualify it with a table alias",
            )
          }
        }
        FoundSingle(cid, name, alias_name)
      }
      None => NotFound
    }
  } else if wc_sources.is_empty() {
    NotFound
  } else if wc_sources.length() == 1 {
    let wc = wc_sources[0]
    FoundWildcard(wc.0, wc.1, wc.2, wc.3)
  } else {
    Ambiguous(
      "column `\{col_name}` is ambiguous across multiple tables; qualify it with a table alias",
    )
  }
}

///|
fn Resolver::lookup_unqualified_frame(
  self : Resolver,
  frame : Frame,
  col_name : String,
) -> FrameLookup {
  self.lookup_unqualified_columns(frame.columns, col_name)
}

///|
fn Resolver::lookup_unqualified_joined(
  self : Resolver,
  left : Frame,
  right : Frame,
  col_name : String,
) -> FrameLookup {
  let columns : Array[FrameColumn] = left.columns.copy()
  for col in right.columns {
    columns.push(col)
  }
  self.lookup_unqualified_columns(columns, col_name)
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
  let key = schema_path_key(parts)
  match self.extern_table_cache.get(key) {
    Some(tid) => Ok(tid)
    None => {
      let short_name = if parts.is_empty() {
        None
      } else {
        Some(parts[parts.length() - 1])
      }
      let rel_columns : Array[@rq.RelationColumn] = match
        self.schema_columns.get(key) {
        Some(cols) => {
          let explicit : Array[@rq.RelationColumn] = []
          for col in cols {
            explicit.push(Single(Some(col)))
          }
          explicit
        }
        None => [Wildcard]
      }
      let rel : @rq.Relation = {
        kind: ExternRef(parts),
        columns: rel_columns,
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
/// from an existing `TableDecl`, mapping the declaration's rel_export contract
/// onto fresh column cids and fresh wildcard origin identities.
fn Resolver::instantiate_table_ref(
  self : Resolver,
  tid : Int32,
  alias_name : String?,
  span : @syntax.Span,
) -> Result[(@rq.TableRef, Frame, RelationScope), SemanticError] {
  let decl = self.tables[tid]
  let tref_id = self.alloc_table_ref_id()
  let effective_alias = match alias_name {
    Some(a) => Some(a)
    None => decl.name
  }
  let is_schema_closed_source = match decl.relation.kind {
    ExternRef(_) => {
      let mut has_wildcard = false
      let mut has_column = false
      for rc in decl.relation.columns {
        match rc {
          Wildcard => has_wildcard = true
          Single(_) => has_column = true
        }
      }
      has_column && !has_wildcard
    }
    _ => false
  }
  let rel_export = self.export_for_table(tid)
  let group_origins : Array[Int32] = []
  for _ in 0..<rel_export.wildcard_group_count {
    group_origins.push(self.alloc_origin_id())
  }
  let ref_cols : Array[(@rq.RelationColumn, Int32)] = []
  let frame_cols : Array[FrameColumn] = []
  let tref_origins : Array[Int32] = []
  let col_cache : Map[String, Int32] = Map([])
  let shadowed_keys : Array[(String, Int32)] = []
  let schema_source_cols : Array[(String, Int32)] = []
  let projected = match decl.relation.kind {
    Pipeline(trs) if trs.last() is Some(Select(cids)) => cids
    _ => []
  }
  for i, rel_col in decl.relation.columns {
    let slot : ExportSlot? = if i < rel_export.slots.length() {
      Some(rel_export.slots[i])
    } else {
      None
    }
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
        let binding = match slot {
          Some(
            ExportSingle(resolved_groups, schema_backed, catalog_backed, slot_provenance)
          ) => {
            let mapped : Array[Int32] = []
            for group in resolved_groups {
              if group >= 0 &&
                group < group_origins.length() &&
                !mapped.contains(group_origins[group]) {
                mapped.push(group_origins[group])
              }
            }
            let provenance = match slot_provenance {
              PhysicalSource | UserBinding | ExportedBinding | WildcardSource =>
                ExportedBinding
            }
            field_binding_new(
              provenance,
              schema_backed || is_schema_closed_source,
              catalog_backed || is_schema_closed_source,
              mapped,
            )
          }
          _ =>
            field_binding_new(
              PhysicalSource,
              is_schema_closed_source,
              is_schema_closed_source,
              [],
            )
        }
        self.set_field_binding(cid, binding)
        ref_cols.push((Single(col_name), cid))
        frame_cols.push(Single(col_name, cid, effective_alias))
        if is_schema_closed_source {
          match col_name {
            Some(n) => schema_source_cols.push((n, cid))
            None => ()
          }
        }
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
        let origin = match slot {
          Some(ExportWildcard(group)) if group >= 0 &&
            group < group_origins.length() => group_origins[group]
          _ => self.alloc_origin_id()
        }
        self.wildcard_binding_origins.set(wc_cid, origin)
        self.set_field_binding(
          wc_cid,
          field_binding_new(WildcardSource, false, false, []),
        )
        if !tref_origins.contains(origin) {
          tref_origins.push(origin)
        }
        ref_cols.push((Wildcard, wc_cid))
        frame_cols.push(All(effective_alias, tid, tref_id, wc_cid))
        self.wildcard_origins.set(wc_cid, Table(tid, tref_id))
      }
    }
  }
  self.table_ref_columns.set(tref_id, ref_cols)
  self.tref_col_cache.set(tref_id, col_cache)
  if !tref_origins.is_empty() {
    self.tref_wildcard_origins.set(tref_id, tref_origins)
  }
  if is_schema_closed_source {
    self.schema_tref_cols.set(tref_id, schema_source_cols)
  }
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
  let (scope, _qid) = self.create_physical_relation_scope(
    effective_alias, tid, tref_id, frame_cols,
  )
  Ok((tref, frame, scope))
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
          self.set_field_binding(
            out_cid,
            physical_binding(false),
          )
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
          self.set_field_binding(out_cid, physical_binding(false))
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
      let tref_origins : Array[Int32] = match
        self.tref_wildcard_origins.get(tref_id) {
        Some(origins) if origins.length() == 1 => [origins[0]]
        _ => []
      }
      let backed = self.schema_tref_cols.contains(tref_id)
      self.set_field_binding(
        cid,
        field_binding_new(
          PhysicalSource,
          backed,
          backed,
          tref_origins,
        ),
      )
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
/// Qualified lookup (`alias.col`) over the unified effective qualified-source
/// view of the current relation scope. Both named lookup and `alias.*`
/// expansion consume the same view, so they cannot disagree.
fn Resolver::lookup_qualified_with_schema(
  self : Resolver,
  frame : Frame,
  scope : RelationScope,
  alias_name : String,
  col_name : String,
) -> FrameLookup {
  let view = self.effective_qualified_columns(frame, scope, alias_name)
  let named_cids : Array[Int32] = []
  let wildcard_origins : Array[Int32] = []
  let mut wildcard_source : (Int32, Int32, Int32)? = None
  for col in view {
    match col {
      Single(Some(n), cid, _) if n == col_name =>
        if !named_cids.contains(cid) {
          named_cids.push(cid)
        }
      All(_, tid, tref_id, wc_cid) => {
        let origin = self.origin_for_wildcard(wc_cid)
        if !wildcard_origins.contains(origin) {
          wildcard_origins.push(origin)
          wildcard_source = Some((tid, tref_id, wc_cid))
        }
      }
      _ => ()
    }
  }
  if named_cids.length() > 1 {
    return Ambiguous(
      "column `\{alias_name}.\{col_name}` is ambiguous",
    )
  }
  if named_cids.length() == 1 {
    let cid = named_cids[0]
    if !wildcard_origins.is_empty() {
      let binding = self.binding_for_cid(cid)
      for origin in wildcard_origins {
        if !binding.resolved_origins.contains(origin) {
          return Ambiguous(
            "column `\{alias_name}.\{col_name}` is ambiguous",
          )
        }
      }
    }
    return FoundSingle(cid, Some(col_name), Some(alias_name))
  }
  if wildcard_origins.length() == 1 {
    match wildcard_source {
      Some((tid, tref_id, wc_cid)) =>
        return FoundWildcard(tid, tref_id, wc_cid, Some(alias_name))
      None => return NotFound
    }
  } else if wildcard_origins.length() > 1 {
    return Ambiguous(
      "table alias `\{alias_name}` is ambiguous; assign distinct aliases in `from`/`join`",
    )
  }
  NotFound
}

///|
fn Resolver::lookup_join_qualified_with_schema(
  self : Resolver,
  left : JoinSide,
  right : JoinSide,
  alias_name : String,
  col_name : String,
) -> FrameLookup {
  if alias_name == "this" {
    return self.lookup_unqualified_frame(left.frame, col_name)
  }
  if alias_name == "that" {
    return self.lookup_unqualified_frame(right.frame, col_name)
  }
  match
    (
      self.lookup_qualified_with_schema(
        left.frame, left.scope, alias_name, col_name,
      ),
      self.lookup_qualified_with_schema(
        right.frame, right.scope, alias_name, col_name,
      ),
    ) {
    (Ambiguous(msg), _) | (_, Ambiguous(msg)) => Ambiguous(msg)
    (NotFound, NotFound) => NotFound
    (NotFound, r) => r
    (l, NotFound) => l
    (_, _) =>
      Ambiguous(
        "table alias `\{alias_name}` is ambiguous across both sides of join; use `this`/`that` or distinct aliases",
      )
  }
}

///|
/// Columns expanded by `alias.*` / `select alias.*` from the unified
/// effective qualified-source view (ordered, respecting per-slot retirement).
fn Resolver::columns_for_alias_with_schema(
  self : Resolver,
  frame : Frame,
  scope : RelationScope,
  alias_name : String,
) -> Array[FrameColumn] {
  self.effective_qualified_columns(frame, scope, alias_name)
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
