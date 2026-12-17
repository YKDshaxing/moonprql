///|
/// Shared rowset prefix node recording the active input relations at any
/// transform point inside a pipeline in O(1) space per step.
priv enum RowsetNode {
  FromRef(Int32)
  JoinWith(Int32?, Int32)
  SetOpWith(Int32?, @rq.SetOpKind, Int32)
}

///|
/// Internal instrumentation counters exposed to whitebox tests to verify
/// strictly linear graph expansion on deep/diamond DAGs and cyclic graphs.
priv struct AnalyzeStats {
  mut expanded_col_states : Int32
  mut expanded_rowset_states : Int32
  mut summary_visits : Int32
}

///|
/// Result of iterative expression dependency collection.
priv struct ExprDeps {
  col_refs : Array[Int32]
  params : Array[String]
  has_sstring : Bool
  has_relation_level_call : Bool
}

///|
/// Work item for iterative expansion of column and rowset graph nodes.
priv enum ExpandItem {
  ColState(Int32, Int32, String?)
  RowsetState(Int32, Int32)
}

///|
/// Predicate seed collected from filter, join, sort, take, aggregate partition,
/// and `remove`/`intersect` matching columns across reachable relations.
priv enum PredicateSeed {
  SeedExpr(@rq.Expr, Int32, Int32, Int32?)
  SeedCid(Int32, Int32, Int32)
}

///|
/// Internal state for building the shared lineage graph and extracting summaries.
priv struct Analyzer {
  query : @rq.Query
  col_meta_by_id : Map[Int32, @rq.ColumnMeta]
  table_decl_by_id : Map[Int32, @rq.TableDecl]
  tref_by_id : Map[Int32, @rq.TableRef]
  cid_tref_slot : Map[Int32, (Int32, Int32)]
  compute_by_cid : Map[Int32, @rq.Compute]
  compute_rowset : Map[Int32, Int32]
  rowsets : Array[RowsetNode]
  /// Maps `tref_id` -> deduplicated `FromRef(tref_id)` rowset ID.
  tref_rowset_id : Map[Int32, Int32]
  /// Maps `table_id` -> final rowset ID of that table's `Pipeline` (or `Loop` step).
  table_final_rowset : Map[Int32, Int32]
  /// Maps `table_id` -> `(pipeline_id, final_select_epoch)` for `Pipeline` / `Loop` step.
  table_final_epoch : Map[Int32, (Int32, Int32)]
  /// Maps `cid` -> `(pipeline_id, def_join_epoch)` for `Compute` and `SetOp` outputs.
  cid_def_epoch : Map[Int32, (Int32, Int32)]
  /// Maps `tref_id` -> `(pipeline_id, def_join_epoch)` for `From`, `Join`, `SetOp` refs.
  tref_def_epoch : Map[Int32, (Int32, Int32)]
  /// Maps `loop_tid` -> list of `loop_tref_id`s referencing that recursive `Loop`.
  loop_trefs_by_tid : Map[Int32, Array[Int32]]
  mut next_pipeline_id : Int32
  source_tables : Array[SourceTable]
  seen_source_tables : Map[String, Bool]
  predicate_seeds : Array[PredicateSeed]
  nodes : Array[LineageNode]
  node_key_to_id : Map[String, Int32]
  edges : Array[LineageEdge]
  edge_keys : Map[String, Bool]
  adj : Array[Array[Int32]]
  node_local_transforms : Map[Int32, Int32]
  node_local_params : Map[Int32, Array[String]]
  node_local_opaque : Map[Int32, Bool]
  node_local_incomplete : Map[Int32, Bool]
  expanded_nodes : Map[Int32, Bool]
  worklist : Array[ExpandItem]
  mut budget_steps : Int32
  mut budget_exceeded : Bool
  stats : AnalyzeStats
}

///|
const LINEAGE_HARD_MAX_DEPTH : Int32 = 512

///|
const LINEAGE_HARD_MAX_STEPS : Int32 = 500_000

///|
fn lineage_charge_steps(steps_ref : Array[Int32], count : Int32) -> Bool {
  if count <= 0 {
    return true
  }
  if count > LINEAGE_HARD_MAX_STEPS - steps_ref[0] {
    steps_ref[0] = LINEAGE_HARD_MAX_STEPS + 1
    return false
  }
  steps_ref[0] += count
  true
}

///|
fn lineage_expr_within_budget(
  root : @rq.Expr,
  steps_ref : Array[Int32],
) -> Bool {
  if !lineage_charge_steps(steps_ref, 1) {
    return false
  }
  let stack : Array[(@rq.Expr, Int32)] = [(root, 1)]
  let push_expr = fn(e : @rq.Expr, d : Int32) -> Bool {
    if d > LINEAGE_HARD_MAX_DEPTH || !lineage_charge_steps(steps_ref, 1) {
      return false
    }
    stack.push((e, d))
    true
  }
  while !stack.is_empty() {
    match stack.pop() {
      None => break
      Some((expr, d)) => {
        if d > LINEAGE_HARD_MAX_DEPTH {
          return false
        }
        match expr.kind {
          ColumnRef(_) | Literal(_) | Param(_) => ()
          Unary(_, inner) | Cast(inner, _) =>
            if !push_expr(inner, d + 1) {
              return false
            }
          Binary(_, l, r) =>
            if !push_expr(r, d + 1) || !push_expr(l, d + 1) {
              return false
            }
          BuiltinCall(_, args) | Array(args) => {
            let mut i = args.length() - 1
            while i >= 0 {
              if !push_expr(args[i], d + 1) {
                return false
              }
              i -= 1
            }
          }
          Case(branches, otherwise) => {
            if otherwise is Some(o) && !push_expr(o, d + 1) {
              return false
            }
            for br in branches {
              if !push_expr(br.1, d + 1) || !push_expr(br.0, d + 1) {
                return false
              }
            }
          }
          SString(parts) | FString(parts) =>
            for part in parts {
              match part {
                Literal(_) =>
                  if !lineage_charge_steps(steps_ref, 1) {
                    return false
                  }
                Expr(inner, _) => if !push_expr(inner, d + 1) { return false }
              }
            }
          Range(s_opt, e_opt) => {
            if e_opt is Some(e) && !push_expr(e, d + 1) {
              return false
            }
            if s_opt is Some(s) && !push_expr(s, d + 1) {
              return false
            }
          }
        }
      }
    }
  }
  true
}

///|
fn lineage_transforms_within_budget(
  transforms : Array[@rq.Transform],
  steps_ref : Array[Int32],
) -> Bool {
  for tr in transforms {
    if !lineage_charge_steps(steps_ref, 1) {
      return false
    }
    match tr {
      Compute(comp) => {
        if !lineage_expr_within_budget(comp.expr, steps_ref) {
          return false
        }
        if comp.window is Some(win) {
          if !lineage_charge_steps(
              steps_ref,
              win.partition.length() + win.sort.length(),
            ) {
            return false
          }
          if win.frame is Some(fr) {
            if fr.start is Some(s) && !lineage_expr_within_budget(s, steps_ref) {
              return false
            }
            if fr.end is Some(e) && !lineage_expr_within_budget(e, steps_ref) {
              return false
            }
          }
        }
      }
      Filter(pred) =>
        if !lineage_expr_within_budget(pred, steps_ref) {
          return false
        }
      Take(tk) => {
        if !lineage_charge_steps(
            steps_ref,
            tk.partition.length() + tk.sort.length(),
          ) {
          return false
        }
        if tk.range_start is Some(s) &&
          !lineage_expr_within_budget(s, steps_ref) {
          return false
        }
        if tk.range_end is Some(e) && !lineage_expr_within_budget(e, steps_ref) {
          return false
        }
      }
      Join(_, right_tref, cond, _) =>
        if !lineage_charge_steps(steps_ref, right_tref.columns.length()) ||
          !lineage_expr_within_budget(cond, steps_ref) {
          return false
        }
      From(tref) =>
        if !lineage_charge_steps(steps_ref, tref.columns.length()) {
          return false
        }
      Select(cids) =>
        if !lineage_charge_steps(steps_ref, cids.length()) {
          return false
        }
      Aggregate(part_cids, agg_cids) =>
        if !lineage_charge_steps(
            steps_ref,
            part_cids.length() + agg_cids.length(),
          ) {
          return false
        }
      Sort(sorts) =>
        if !lineage_charge_steps(steps_ref, sorts.length()) {
          return false
        }
      SetOp(_, bottom_tref, mapping, _) =>
        if !lineage_charge_steps(
            steps_ref,
            bottom_tref.columns.length() + mapping.length(),
          ) {
          return false
        }
    }
  }
  true
}

///|
fn lineage_relation_within_budget(
  rel : @rq.Relation,
  steps_ref : Array[Int32],
) -> Bool {
  if !lineage_charge_steps(steps_ref, 1 + rel.columns.length()) {
    return false
  }
  match rel.kind {
    ExternRef(_) => true
    Literal(_, rows) => {
      for row in rows {
        if !lineage_charge_steps(steps_ref, 1) {
          return false
        }
        for cell in row {
          if !lineage_expr_within_budget(cell, steps_ref) {
            return false
          }
        }
      }
      true
    }
    SString(parts) => {
      for part in parts {
        if !lineage_charge_steps(steps_ref, 1) {
          return false
        }
        if part is Expr(inner, _) &&
          !lineage_expr_within_budget(inner, steps_ref) {
          return false
        }
      }
      true
    }
    Pipeline(transforms) =>
      lineage_transforms_within_budget(transforms, steps_ref)
    Loop(initial, self_ref, transforms) =>
      lineage_charge_steps(
        steps_ref,
        initial.columns.length() + self_ref.columns.length(),
      ) &&
      lineage_transforms_within_budget(transforms, steps_ref)
  }
}

///|
/// Non-recursive structural height (`<= 512`) and cumulative node budget (`<= 500,000`)
/// precheck for direct-IR `@rq.Query` lineage entrypoints.
fn lineage_query_within_budget(query : @rq.Query) -> Bool {
  let steps_ref : Array[Int32] = [0]
  if !lineage_relation_within_budget(query.relation, steps_ref) {
    return false
  }
  for tbl in query.tables {
    if !lineage_relation_within_budget(tbl.relation, steps_ref) {
      return false
    }
  }
  for col in query.columns {
    if !lineage_charge_steps(steps_ref, 1) {
      return false
    }
    if col.origin is Computed(expr, _) &&
      !lineage_expr_within_budget(expr, steps_ref) {
      return false
    }
  }
  true
}

///|
fn empty_incomplete_lineage(query : @rq.Query) -> QueryLineage {
  {
    target: query.def.target,
    source_tables: [],
    columns: [],
    predicate_sources: [],
    predicate_params: [],
    has_opaque_predicate: false,
    is_incomplete: true,
    nodes: [],
    edges: [],
  }
}

///|
fn tag_bit(tag : TransformTag) -> Int32 {
  match tag {
    Derived => 1
    Aggregated => 2
    Windowed => 4
    Joined => 8
    SetOp => 16
    Looped => 32
    SStringOpaque => 64
  }
}

///|
fn mask_to_tags(mask : Int32) -> Array[TransformTag] {
  let out : Array[TransformTag] = []
  if (mask & 1) != 0 {
    out.push(Derived)
  }
  if (mask & 2) != 0 {
    out.push(Aggregated)
  }
  if (mask & 4) != 0 {
    out.push(Windowed)
  }
  if (mask & 8) != 0 {
    out.push(Joined)
  }
  if (mask & 16) != 0 {
    out.push(SetOp)
  }
  if (mask & 32) != 0 {
    out.push(Looped)
  }
  if (mask & 64) != 0 {
    out.push(SStringOpaque)
  }
  out
}

///|
fn tags_to_mask(tags : Array[TransformTag]) -> Int32 {
  let mut mask : Int32 = 0
  for t in tags {
    mask = mask | tag_bit(t)
  }
  mask
}

///|
fn role_rank(role : DependencyRole) -> Int32 {
  match role {
    Direct => 3
    WindowContext => 2
    RelationLevel => 1
    Predicate => 0
  }
}

///|
fn role_id(role : DependencyRole) -> Int32 {
  match role {
    Direct => 0
    WindowContext => 1
    RelationLevel => 2
    Predicate => 3
  }
}

///|
fn combine_role(
  current : DependencyRole,
  edge_role : DependencyRole,
) -> DependencyRole {
  match current {
    Direct => edge_role
    WindowContext =>
      match edge_role {
        RelationLevel => RelationLevel
        Predicate => Predicate
        _ => WindowContext
      }
    RelationLevel =>
      match edge_role {
        Predicate => Predicate
        _ => RelationLevel
      }
    Predicate => Predicate
  }
}

///|
fn opt_int_key(v : Int32?) -> String {
  match v {
    Some(n) => n.to_string()
    None => "-"
  }
}

///|
fn opt_str_key(v : String?) -> String {
  match v {
    Some(s) => "s:\{s.length()}:\{s}"
    None => "-"
  }
}

///|
fn path_key(parts : Array[String]) -> String {
  let sb = StringBuilder()
  for i in 0..<parts.length() {
    if i > 0 {
      sb.write_char('|')
    }
    sb.write_string(parts[i].length().to_string())
    sb.write_char(':')
    sb.write_string(parts[i])
  }
  sb.to_string()
}

///|
fn last_select_cids(transforms : Array[@rq.Transform]) -> Array[Int32]? {
  let mut i = transforms.length() - 1
  while i >= 0 {
    match transforms[i] {
      Select(cids) => return Some(cids)
      _ => ()
    }
    i -= 1
  }
  None
}

///|
fn is_relation_level_builtin(name : String) -> Bool {
  name == "std.count"
}

///|
/// Iteratively collect column refs, parameters, s-string opacity, and calls
/// with relation-level dependencies from an `@rq.Expr` without recursion.
fn collect_expr_deps(root : @rq.Expr) -> ExprDeps {
  let col_refs : Array[Int32] = []
  let params : Array[String] = []
  let mut has_sstring = false
  let mut has_relation_level_call = false
  let stack : Array[@rq.Expr] = [root]
  while !stack.is_empty() {
    match stack.pop() {
      None => break
      Some(expr) =>
        match expr.kind {
          ColumnRef(cid) => col_refs.push(cid)
          Literal(_) => ()
          Param(name) => params.push(name)
          Unary(_, inner) => stack.push(inner)
          Binary(_, lhs, rhs) => {
            stack.push(rhs)
            stack.push(lhs)
          }
          BuiltinCall("std.rank" | "std.rank_dense" | "std.row_number", _) =>
            // Scalar ranking arguments are validation-only. The rank depends
            // on the rowset here and on the partition/order keys on its Compute.
            has_relation_level_call = true
          BuiltinCall(name, args) => {
            if args.is_empty() && is_relation_level_builtin(name) {
              has_relation_level_call = true
            }
            let mut i = args.length() - 1
            while i >= 0 {
              stack.push(args[i])
              i -= 1
            }
          }
          Cast(inner, _) => stack.push(inner)
          Case(branches, otherwise) => {
            match otherwise {
              Some(o) => stack.push(o)
              None => ()
            }
            let mut i = branches.length() - 1
            while i >= 0 {
              let (cond, val) = branches[i]
              stack.push(val)
              stack.push(cond)
              i -= 1
            }
          }
          SString(parts) => {
            has_sstring = true
            let mut i = parts.length() - 1
            while i >= 0 {
              match parts[i] {
                Expr(e, _) => stack.push(e)
                Literal(_) => ()
              }
              i -= 1
            }
          }
          FString(parts) => {
            let mut i = parts.length() - 1
            while i >= 0 {
              match parts[i] {
                Expr(e, _) => stack.push(e)
                Literal(_) => ()
              }
              i -= 1
            }
          }
          Array(items) => {
            let mut i = items.length() - 1
            while i >= 0 {
              stack.push(items[i])
              i -= 1
            }
          }
          Range(start_opt, end_opt) => {
            match end_opt {
              Some(e) => stack.push(e)
              None => ()
            }
            match start_opt {
              Some(s) => stack.push(s)
              None => ()
            }
          }
        }
    }
  }
  { col_refs, params, has_sstring, has_relation_level_call, }
}

///|
fn collect_interp_parts_deps(parts : Array[@rq.InterpolatePart]) -> ExprDeps {
  let col_refs : Array[Int32] = []
  let params : Array[String] = []
  let mut has_sstring = false
  let mut has_relation_level_call = false
  for part in parts {
    match part {
      Literal(_) => ()
      Expr(e, _) => {
        let d = collect_expr_deps(e)
        for c in d.col_refs {
          col_refs.push(c)
        }
        for p in d.params {
          params.push(p)
        }
        if d.has_sstring {
          has_sstring = true
        }
        if d.has_relation_level_call {
          has_relation_level_call = true
        }
      }
    }
  }
  { col_refs, params, has_sstring, has_relation_level_call, }
}

///|
fn Analyzer::new(query : @rq.Query) -> Analyzer {
  let col_meta_by_id : Map[Int32, @rq.ColumnMeta] = Map([])
  for meta in query.columns {
    col_meta_by_id.set(meta.id, meta)
  }
  let table_decl_by_id : Map[Int32, @rq.TableDecl] = Map([])
  for decl in query.tables {
    table_decl_by_id.set(decl.id, decl)
  }
  {
    query,
    col_meta_by_id,
    table_decl_by_id,
    tref_by_id: Map([]),
    cid_tref_slot: Map([]),
    compute_by_cid: Map([]),
    compute_rowset: Map([]),
    rowsets: [],
    tref_rowset_id: Map([]),
    table_final_rowset: Map([]),
    table_final_epoch: Map([]),
    cid_def_epoch: Map([]),
    tref_def_epoch: Map([]),
    loop_trefs_by_tid: Map([]),
    next_pipeline_id: 0,
    source_tables: [],
    seen_source_tables: Map([]),
    predicate_seeds: [],
    nodes: [],
    node_key_to_id: Map([]),
    edges: [],
    edge_keys: Map([]),
    adj: [],
    node_local_transforms: Map([]),
    node_local_params: Map([]),
    node_local_opaque: Map([]),
    node_local_incomplete: Map([]),
    expanded_nodes: Map([]),
    worklist: [],
    budget_steps: 0,
    budget_exceeded: false,
    stats: {
      expanded_col_states: 0,
      expanded_rowset_states: 0,
      summary_visits: 0,
    },
  }
}

///|
fn Analyzer::charge_budget(self : Analyzer, count : Int32) -> Bool {
  if self.budget_exceeded {
    return false
  }
  if count <= 0 {
    return true
  }
  if count > LINEAGE_HARD_MAX_STEPS - self.budget_steps {
    self.budget_steps = LINEAGE_HARD_MAX_STEPS + 1
    self.budget_exceeded = true
    return false
  }
  self.budget_steps += count
  true
}

///|
fn Analyzer::alloc_pipeline_id(self : Analyzer) -> Int32 {
  let id = self.next_pipeline_id
  self.next_pipeline_id += 1
  id
}

///|
fn Analyzer::push_rowset(self : Analyzer, node : RowsetNode) -> Int32 {
  let id = self.rowsets.length()
  self.rowsets.push(node)
  id
}

///|
fn Analyzer::get_or_create_tref_rowset_id(
  self : Analyzer,
  tref_id : Int32,
) -> Int32 {
  match self.tref_rowset_id.get(tref_id) {
    Some(id) => id
    None => {
      let id = self.push_rowset(FromRef(tref_id))
      self.tref_rowset_id.set(tref_id, id)
      id
    }
  }
}

///|
fn Analyzer::record_source_table(
  self : Analyzer,
  kind : SourceKind,
  table_id : Int32?,
  path : Array[String],
  name : String?,
) -> Unit {
  let key = "\{kind.as_str()}:\{opt_int_key(table_id)}:\{path_key(path)}:\{opt_str_key(name)}"
  if !self.seen_source_tables.contains(key) {
    self.seen_source_tables.set(key, true)
    self.source_tables.push({ kind, table_id, path, name, })
  }
}

///|
fn Analyzer::register_table_ref(
  self : Analyzer,
  tref : @rq.TableRef,
  pid : Int32,
  def_epoch : Int32,
  pending_tids : Array[Int32],
) -> Unit {
  self.tref_by_id.set(tref.id, tref)
  self.tref_def_epoch.set(tref.id, (pid, def_epoch))
  for idx in 0..<tref.columns.length() {
    let (_, cid) = tref.columns[idx]
    if !self.cid_tref_slot.contains(cid) {
      self.cid_tref_slot.set(cid, (tref.id, idx))
    }
  }
  match self.table_decl_by_id.get(tref.source) {
    Some(decl) =>
      match decl.relation.kind {
        Loop(_, self_ref, _) if self_ref.id != tref.id =>
          match self.loop_trefs_by_tid.get(tref.source) {
            Some(arr) => if !arr.contains(tref.id) { arr.push(tref.id) }
            None => self.loop_trefs_by_tid.set(tref.source, [tref.id])
          }
        _ => ()
      }
    None => ()
  }
  pending_tids.push(tref.source)
}

///|
fn Analyzer::index_transforms(
  self : Analyzer,
  transforms : Array[@rq.Transform],
  owner_tid : Int32?,
  pending_tids : Array[Int32],
) -> (Int32, Int32, Int32?) {
  let pid = self.alloc_pipeline_id()
  let mut epoch : Int32 = 0
  let mut cur_rowset : Int32? = None
  for tr in transforms {
    match tr {
      From(tref) => {
        self.register_table_ref(tref, pid, epoch, pending_tids)
        let rs = self.get_or_create_tref_rowset_id(tref.id)
        cur_rowset = Some(rs)
      }
      Join(_, with_ref, cond_expr, _) => {
        // Right-side columns are introduced at `epoch` (before incrementing to `epoch + 1`),
        // so any consumer after this Join (epoch >= `epoch + 1`) sees `def_epoch < use_epoch`
        // and marks the crossing edge as `Joined`.
        self.register_table_ref(with_ref, pid, epoch, pending_tids)
        let rs = self.push_rowset(JoinWith(cur_rowset, with_ref.id))
        self.predicate_seeds.push(SeedExpr(cond_expr, pid, epoch, Some(rs)))
        cur_rowset = Some(rs)
        epoch += 1
      }
      SetOp(kind, bottom, col_map, _) => {
        self.register_table_ref(bottom, pid, epoch, pending_tids)
        for triple in col_map {
          let (out_cid, left_cid, right_cid) = triple
          self.cid_def_epoch.set(out_cid, (pid, epoch))
          match kind {
            Remove | Intersect => {
              self.predicate_seeds.push(SeedCid(left_cid, pid, epoch))
              self.predicate_seeds.push(SeedCid(right_cid, pid, epoch))
            }
            Append => ()
          }
        }
        let rs = self.push_rowset(SetOpWith(cur_rowset, kind, bottom.id))
        cur_rowset = Some(rs)
      }
      Compute(comp) => {
        self.compute_by_cid.set(comp.id, comp)
        self.cid_def_epoch.set(comp.id, (pid, epoch))
        match cur_rowset {
          Some(rs) => self.compute_rowset.set(comp.id, rs)
          None => ()
        }
      }
      Filter(expr) =>
        self.predicate_seeds.push(SeedExpr(expr, pid, epoch, cur_rowset))
      Sort(sorts) =>
        for s in sorts {
          self.predicate_seeds.push(SeedCid(s.column, pid, epoch))
        }
      Take(take) => {
        for pcid in take.partition {
          self.predicate_seeds.push(SeedCid(pcid, pid, epoch))
        }
        for s in take.sort {
          self.predicate_seeds.push(SeedCid(s.column, pid, epoch))
        }
        match take.range_start {
          Some(e) =>
            self.predicate_seeds.push(SeedExpr(e, pid, epoch, cur_rowset))
          None => ()
        }
        match take.range_end {
          Some(e) =>
            self.predicate_seeds.push(SeedExpr(e, pid, epoch, cur_rowset))
          None => ()
        }
      }
      Aggregate(partition_cids, _) =>
        for pcid in partition_cids {
          self.predicate_seeds.push(SeedCid(pcid, pid, epoch))
        }
      Select(_) => ()
    }
  }
  match owner_tid {
    Some(tid) => {
      self.table_final_epoch.set(tid, (pid, epoch))
      match cur_rowset {
        Some(rs) => self.table_final_rowset.set(tid, rs)
        None => ()
      }
    }
    None => ()
  }
  (pid, epoch, cur_rowset)
}

///|
fn Analyzer::index_relation(
  self : Analyzer,
  rel : @rq.Relation,
  owner_tid : Int32?,
  owner_name : String?,
  pending_tids : Array[Int32],
) -> (Int32, Int32, Int32?) {
  match rel.kind {
    ExternRef(path) => {
      let short_name = match owner_name {
        Some(_) => owner_name
        None =>
          if path.is_empty() {
            None
          } else {
            Some(path[path.length() - 1])
          }
      }
      self.record_source_table(ExternTable, owner_tid, path, short_name)
      (-1, 0, None)
    }
    Literal(_, _) => {
      self.record_source_table(InlineLiteral, owner_tid, [], owner_name)
      (-1, 0, None)
    }
    SString(_) => {
      self.record_source_table(SStringRelation, owner_tid, [], owner_name)
      (-1, 0, None)
    }
    Pipeline(transforms) =>
      self.index_transforms(transforms, owner_tid, pending_tids)
    Loop(initial, self_ref, step) => {
      let init_pid = self.alloc_pipeline_id()
      self.register_table_ref(initial, init_pid, 0, pending_tids)
      let self_pid = self.alloc_pipeline_id()
      self.register_table_ref(self_ref, self_pid, 0, pending_tids)
      self.index_transforms(step, owner_tid, pending_tids)
    }
  }
}

///|
/// Index the root relation and all reachable `TableDecl`s iteratively (cycle-safe).
fn Analyzer::build_index(self : Analyzer) -> (Int32, Int32, Int32?) {
  let pending_tids : Array[Int32] = []
  let visited_tids : Map[Int32, Bool] = Map([])
  let root_info = self.index_relation(
    self.query.relation,
    None,
    None,
    pending_tids,
  )
  let mut cursor : Int32 = 0
  while cursor < pending_tids.length() {
    let tid = pending_tids[cursor]
    cursor += 1
    if visited_tids.contains(tid) {
      continue
    }
    visited_tids.set(tid, true)
    match self.table_decl_by_id.get(tid) {
      Some(decl) => {
        let _ = self.index_relation(
          decl.relation,
          Some(decl.id),
          decl.name,
          pending_tids,
        )
      }
      None => ()
    }
  }
  // Ensure `loop_trefs_by_tid` also captures `From(loop_tref)` that appeared before
  // the `Loop` decl itself was visited (already handled because `table_decl_by_id`
  // was pre-populated before indexing).
  root_info
}

///|
fn Analyzer::get_or_create_node(
  self : Analyzer,
  key : String,
  make_node : (Int32) -> LineageNode,
) -> Int32 {
  match self.node_key_to_id.get(key) {
    Some(id) => id
    None => {
      let id = self.nodes.length()
      self.nodes.push(make_node(id))
      self.adj.push([])
      self.node_key_to_id.set(key, id)
      id
    }
  }
}

///|
fn Analyzer::get_or_create_output_node(
  self : Analyzer,
  index : Int32,
  cid : Int32?,
  name : String?,
  is_wildcard : Bool,
) -> Int32 {
  let key = "out:\{index}"
  self.get_or_create_node(key, fn(id) {
    {
      id,
      kind: OutputColumn,
      output_index: Some(index),
      cid,
      table_id: None,
      table_ref_id: None,
      source_kind: None,
      table_path: [],
      table_alias: None,
      name,
      is_wildcard,
    }
  })
}

///|
fn Analyzer::get_or_create_col_node(
  self : Analyzer,
  cid : Int32,
  projected_col : String?,
) -> Int32 {
  let key = "col:\{cid}:\{opt_str_key(projected_col)}"
  let meta_opt = self.col_meta_by_id.get(cid)
  let col_name : String? = match projected_col {
    Some(_) => projected_col
    None =>
      match meta_opt {
        Some(m) => m.name
        None => None
      }
  }
  let (tid_opt, tref_opt, is_wc) : (Int32?, Int32?, Bool) = match meta_opt {
    Some(m) =>
      match m.origin {
        TableColumn(tid, tref_id, _) => (Some(tid), Some(tref_id), false)
        TableWildcard(tid, tref_id) =>
          (Some(tid), Some(tref_id), projected_col is None)
        _ => (None, None, false)
      }
    None => (None, None, false)
  }
  let node_id = self.get_or_create_node(key, fn(id) {
    {
      id,
      kind: Column,
      output_index: None,
      cid: Some(cid),
      table_id: tid_opt,
      table_ref_id: tref_opt,
      source_kind: None,
      table_path: [],
      table_alias: None,
      name: col_name,
      is_wildcard: is_wc,
    }
  })
  if !self.expanded_nodes.contains(node_id) {
    self.expanded_nodes.set(node_id, true)
    if self.charge_budget(1) {
      self.worklist.push(ColState(node_id, cid, projected_col))
    } else {
      self.mark_node_incomplete(node_id)
    }
  }
  node_id
}

///|
fn Analyzer::get_or_create_source_node(
  self : Analyzer,
  kind : SourceKind,
  table_id : Int32?,
  table_ref_id : Int32?,
  table_path : Array[String],
  table_alias : String?,
  column : String?,
  is_wildcard : Bool,
) -> Int32 {
  let norm_col : String? = if is_wildcard { None } else { column }
  let key = "src:\{kind.as_str()}:\{opt_int_key(table_id)}:\{opt_int_key(table_ref_id)}:\{path_key(table_path)}:\{opt_str_key(norm_col)}:\{is_wildcard}"
  self.get_or_create_node(key, fn(id) {
    {
      id,
      kind: SourceColumn,
      output_index: None,
      cid: None,
      table_id,
      table_ref_id,
      source_kind: Some(kind),
      table_path,
      table_alias,
      name: norm_col,
      is_wildcard,
    }
  })
}

///|
fn Analyzer::get_or_create_rowset_node(
  self : Analyzer,
  rowset_id : Int32,
) -> Int32 {
  let key = "rs:\{rowset_id}"
  let node_id = self.get_or_create_node(key, fn(id) {
    {
      id,
      kind: RelationInput,
      output_index: None,
      cid: None,
      table_id: None,
      table_ref_id: None,
      source_kind: None,
      table_path: [],
      table_alias: None,
      name: None,
      is_wildcard: true,
    }
  })
  if !self.expanded_nodes.contains(node_id) {
    self.expanded_nodes.set(node_id, true)
    if self.charge_budget(1) {
      self.worklist.push(RowsetState(node_id, rowset_id))
    } else {
      self.mark_node_incomplete(node_id)
    }
  }
  node_id
}

///|
fn Analyzer::add_node_transform(
  self : Analyzer,
  node_id : Int32,
  tag : TransformTag,
) -> Unit {
  let prev = match self.node_local_transforms.get(node_id) {
    Some(m) => m
    None => 0
  }
  self.node_local_transforms.set(node_id, prev | tag_bit(tag))
}

///|
fn Analyzer::add_node_param(
  self : Analyzer,
  node_id : Int32,
  param_name : String,
) -> Unit {
  match self.node_local_params.get(node_id) {
    Some(arr) => if !arr.contains(param_name) { arr.push(param_name) }
    None => self.node_local_params.set(node_id, [param_name])
  }
}

///|
fn Analyzer::mark_node_opaque(self : Analyzer, node_id : Int32) -> Unit {
  self.node_local_opaque.set(node_id, true)
  self.add_node_transform(node_id, SStringOpaque)
}

///|
fn Analyzer::mark_node_incomplete(self : Analyzer, node_id : Int32) -> Unit {
  self.node_local_incomplete.set(node_id, true)
}

///|
fn Analyzer::add_edge(
  self : Analyzer,
  from_node : Int32,
  to_node : Int32,
  role : DependencyRole,
  transforms_mask : Int32,
  via_table_ref_id : Int32?,
  via_table_alias : String?,
) -> Unit {
  let key = "\{from_node}->\{to_node}:\{role_id(role)}:\{transforms_mask}:\{opt_int_key(via_table_ref_id)}:\{opt_str_key(via_table_alias)}"
  if self.edge_keys.contains(key) {
    return
  }
  self.edge_keys.set(key, true)
  let edge_idx = self.edges.length()
  self.edges.push({
    from_node,
    to_node,
    role,
    transforms: mask_to_tags(transforms_mask),
    via_table_ref_id,
    via_table_alias,
  })
  self.adj[from_node].push(edge_idx)
}

///|
/// Return the `(pipeline_id, def_join_epoch)` where `cid` was defined, if known.
/// For on-demand `SetOpWildcard`-materialized columns absent from `SetOp.col_map`,
/// iteratively follows `right_cid` (whose `bottom` `TableRef` carries the exact
/// `SetOp` epoch) with a cycle guard, falling back to `left_cid` if needed.
fn Analyzer::cid_epoch_info(self : Analyzer, cid : Int32) -> (Int32, Int32)? {
  let visited : Map[Int32, Bool] = Map([])
  let stack : Array[Int32] = [cid]
  while !stack.is_empty() {
    match stack.pop() {
      None => break
      Some(cur) => {
        if visited.contains(cur) {
          continue
        }
        visited.set(cur, true)
        match self.cid_def_epoch.get(cur) {
          Some(info) => return Some(info)
          None => ()
        }
        match self.col_meta_by_id.get(cur) {
          Some(meta) =>
            match meta.origin {
              TableColumn(_, tref_id, _) | TableWildcard(_, tref_id) =>
                match self.tref_def_epoch.get(tref_id) {
                  Some(info) => return Some(info)
                  None => ()
                }
              SetOp(_, left_cid, right_cid) => {
                // Push `left_cid` first so `right_cid` (the `bottom` ref of this
                // `SetOp`, always defined at this `SetOp`'s exact epoch) pops first.
                stack.push(left_cid)
                stack.push(right_cid)
              }
              _ =>
                match self.cid_tref_slot.get(cur) {
                  Some((tref_id, _)) =>
                    match self.tref_def_epoch.get(tref_id) {
                      Some(info) => return Some(info)
                      None => ()
                    }
                  None => ()
                }
            }
          None => ()
        }
      }
    }
  }
  None
}

///|
/// Determine whether referencing `target_cid` from `(caller_pid, caller_epoch)`
/// crosses a `Transform::Join` in the same pipeline.
fn Analyzer::crosses_join(
  self : Analyzer,
  caller_pid : Int32,
  caller_epoch : Int32,
  target_cid : Int32,
) -> Bool {
  if caller_pid < 0 || caller_epoch <= 0 {
    return false
  }
  match self.cid_epoch_info(target_cid) {
    Some((def_pid, def_epoch)) =>
      def_pid == caller_pid && def_epoch < caller_epoch
    None => false
  }
}

///|
fn Analyzer::link_to_cid(
  self : Analyzer,
  from_node : Int32,
  target_cid : Int32,
  projected_col : String?,
  role : DependencyRole,
  base_mask : Int32,
  caller_pid : Int32,
  caller_epoch : Int32,
  via_tref_id : Int32?,
  via_tref_alias : String?,
) -> Unit {
  let mask = if self.crosses_join(caller_pid, caller_epoch, target_cid) {
    base_mask | tag_bit(Joined)
  } else {
    base_mask
  }
  let target_node = self.get_or_create_col_node(target_cid, projected_col)
  self.add_edge(from_node, target_node, role, mask, via_tref_id, via_tref_alias)
}

///|
fn Analyzer::attach_expr_deps(
  self : Analyzer,
  owner_node : Int32,
  expr : @rq.Expr,
  role : DependencyRole,
  edge_mask : Int32,
  caller_pid : Int32,
  caller_epoch : Int32,
  rowset_opt : Int32?,
) -> Unit {
  let deps = collect_expr_deps(expr)
  for p in deps.params {
    self.add_node_param(owner_node, p)
  }
  if deps.has_sstring {
    self.mark_node_opaque(owner_node)
  }
  for ref_cid in deps.col_refs {
    self.link_to_cid(
      owner_node,
      ref_cid,
      None,
      role,
      edge_mask,
      caller_pid,
      caller_epoch,
      None,
      None,
    )
  }
  if deps.has_relation_level_call {
    match rowset_opt {
      Some(rs_id) => {
        let rs_node = self.get_or_create_rowset_node(rs_id)
        self.add_edge(owner_node, rs_node, RelationLevel, edge_mask, None, None)
      }
      None => self.mark_node_incomplete(owner_node)
    }
  }
}

///|
fn Analyzer::attach_interp_parts(
  self : Analyzer,
  owner_node : Int32,
  parts : Array[@rq.InterpolatePart],
  role : DependencyRole,
  edge_mask : Int32,
  caller_pid : Int32,
  caller_epoch : Int32,
) -> Unit {
  let deps = collect_interp_parts_deps(parts)
  for p in deps.params {
    self.add_node_param(owner_node, p)
  }
  if deps.has_sstring {
    self.mark_node_opaque(owner_node)
  }
  for ref_cid in deps.col_refs {
    self.link_to_cid(
      owner_node,
      ref_cid,
      None,
      role,
      edge_mask,
      caller_pid,
      caller_epoch,
      None,
      None,
    )
  }
}

///|
fn Analyzer::expand_literal_slot(
  self : Analyzer,
  owner_node : Int32,
  table_id : Int32?,
  tref_id : Int32?,
  tref_alias : String?,
  col_names : Array[String],
  rows : Array[Array[@rq.Expr]],
  slot_index : Int32?,
  col_name_fallback : String?,
  via_tref_id : Int32?,
  via_tref_alias : String?,
) -> Unit {
  let resolved_slot : Int32? = match slot_index {
    Some(idx) if idx >= 0 && idx < col_names.length() => Some(idx)
    Some(_) => None
    None =>
      match col_name_fallback {
        Some(target_name) => {
          let mut found : Int32? = None
          for i in 0..<col_names.length() {
            if col_names[i] == target_name {
              match found {
                None => found = Some(i)
                Some(_) => {
                  found = None
                  break
                }
              }
            }
          }
          found
        }
        None => None
      }
  }
  match resolved_slot {
    Some(idx) => {
      let src_node = self.get_or_create_source_node(
        InlineLiteral,
        table_id,
        tref_id,
        [],
        tref_alias,
        Some(col_names[idx]),
        false,
      )
      self.add_edge(
        owner_node,
        src_node,
        Direct,
        0,
        via_tref_id,
        via_tref_alias,
      )
      for row in rows {
        if idx < row.length() {
          self.attach_expr_deps(owner_node, row[idx], Direct, 0, -1, 0, None)
        } else {
          self.mark_node_incomplete(owner_node)
        }
      }
    }
    None => {
      let src_node = self.get_or_create_source_node(
        InlineLiteral,
        table_id,
        tref_id,
        [],
        tref_alias,
        None,
        true,
      )
      self.add_edge(
        owner_node,
        src_node,
        Direct,
        0,
        via_tref_id,
        via_tref_alias,
      )
      self.mark_node_incomplete(owner_node)
    }
  }
}

///|
fn Analyzer::is_wildcard_cid(self : Analyzer, cid : Int32) -> Bool {
  match self.col_meta_by_id.get(cid) {
    Some(meta) =>
      match meta.origin {
        TableWildcard(_, _) => true
        SetOp(_, left_cid, right_cid) =>
          match self.cid_tref_slot.get(cid) {
            Some((tref_id, slot_idx)) =>
              match self.tref_by_id.get(tref_id) {
                Some(tref) if slot_idx < tref.columns.length() =>
                  tref.columns[slot_idx].0 == Wildcard
                _ =>
                  meta.name is None &&
                  (
                    self.is_wildcard_cid_shallow(left_cid) ||
                    self.is_wildcard_cid_shallow(right_cid)
                  )
              }
            None =>
              meta.name is None &&
              (
                self.is_wildcard_cid_shallow(left_cid) ||
                self.is_wildcard_cid_shallow(right_cid)
              )
          }
        LoopCol(init_cid, _) =>
          match self.cid_tref_slot.get(cid) {
            Some((tref_id, slot_idx)) =>
              match self.tref_by_id.get(tref_id) {
                Some(tref) if slot_idx < tref.columns.length() =>
                  tref.columns[slot_idx].0 == Wildcard
                _ => meta.name is None && self.is_wildcard_cid_shallow(init_cid)
              }
            None => meta.name is None && self.is_wildcard_cid_shallow(init_cid)
          }
        _ => false
      }
    None => false
  }
}

///|
fn Analyzer::is_wildcard_cid_shallow(self : Analyzer, cid : Int32) -> Bool {
  match self.col_meta_by_id.get(cid) {
    Some(meta) =>
      match meta.origin {
        TableWildcard(_, _) => true
        SetOp(_, _, _) | LoopCol(_, _) => meta.name is None
        _ => false
      }
    None => false
  }
}

///|
/// Resolve a column slot inside a `TableDecl` with `RelationKind::Pipeline(transforms)`.
fn Analyzer::expand_pipeline_table_slot(
  self : Analyzer,
  owner_node : Int32,
  decl : @rq.TableDecl,
  transforms : Array[@rq.Transform],
  slot_idx_opt : Int32?,
  explicit_col_name : String?,
  is_wildcard_ref : Bool,
  projected_col : String?,
  via_tref_id : Int32?,
  via_tref_alias : String?,
) -> Unit {
  let select_cids = match last_select_cids(transforms) {
    Some(cids) => cids
    None => {
      self.mark_node_incomplete(owner_node)
      return
    }
  }
  let rel_cols = decl.relation.columns
  if select_cids.length() != rel_cols.length() {
    self.mark_node_incomplete(owner_node)
  }
  let (inner_pid, inner_epoch) = match self.table_final_epoch.get(decl.id) {
    Some(pair) => pair
    None => (-1, 0)
  }
  // 1. Existing positional slot (covers explicit Single, anonymous Single(None), and Wildcard).
  match slot_idx_opt {
    Some(idx) if idx >= 0 && idx < rel_cols.length() => {
      if idx >= select_cids.length() {
        self.mark_node_incomplete(owner_node)
        return
      }
      let target_cid = select_cids[idx]
      let pass_proj : String? = match rel_cols[idx] {
        Wildcard => projected_col
        Single(_) => None
      }
      self.link_to_cid(
        owner_node,
        target_cid,
        pass_proj,
        Direct,
        0,
        inner_pid,
        inner_epoch,
        via_tref_id,
        via_tref_alias,
      )
      return
    }
    _ => ()
  }
  // 2. Appended wildcard-materialized named column (`materialize_table_ref_column`),
  //    or synthetic TableColumn without slot alignment.
  if !is_wildcard_ref {
    let target_name = match projected_col {
      Some(n) => Some(n)
      None => explicit_col_name
    }
    // A known appended slot comes from the wildcard, even when a projected
    // column has the same name. Only synthetic references lack a slot.
    match (slot_idx_opt, target_name) {
      (None, Some(cname)) if !cname.is_empty() => {
        let matched_singles : Array[Int32] = []
        for i in 0..<rel_cols.length() {
          match rel_cols[i] {
            Single(Some(n)) if n == cname && i < select_cids.length() =>
              matched_singles.push(i)
            _ => ()
          }
        }
        if matched_singles.length() == 1 {
          self.link_to_cid(
            owner_node,
            select_cids[matched_singles[0]],
            None,
            Direct,
            0,
            inner_pid,
            inner_epoch,
            via_tref_id,
            via_tref_alias,
          )
          return
        } else if matched_singles.length() > 1 {
          self.mark_node_incomplete(owner_node)
          for midx in matched_singles {
            self.link_to_cid(
              owner_node,
              select_cids[midx],
              None,
              Direct,
              0,
              inner_pid,
              inner_epoch,
              via_tref_id,
              via_tref_alias,
            )
          }
          return
        }
      }
      _ => ()
    }
    // Drill through Wildcard slot(s): only project `target_name` when there is a UNIQUE Wildcard.
    let wc_indices : Array[Int32] = []
    for i in 0..<rel_cols.length() {
      if rel_cols[i] == Wildcard && i < select_cids.length() {
        wc_indices.push(i)
      }
    }
    if wc_indices.length() == 1 {
      self.link_to_cid(
        owner_node,
        select_cids[wc_indices[0]],
        target_name,
        Direct,
        0,
        inner_pid,
        inner_epoch,
        via_tref_id,
        via_tref_alias,
      )
    } else if wc_indices.length() > 1 {
      // Multiple candidate wildcards: keep all candidates as wildcards (`None`) and mark incomplete.
      self.mark_node_incomplete(owner_node)
      for widx in wc_indices {
        self.link_to_cid(
          owner_node,
          select_cids[widx],
          None,
          Direct,
          0,
          inner_pid,
          inner_epoch,
          via_tref_id,
          via_tref_alias,
        )
      }
    } else {
      self.mark_node_incomplete(owner_node)
    }
    return
  }
  // 3. Fallback for synthetic TableWildcard without positional slot match.
  let wc_indices : Array[Int32] = []
  for i in 0..<rel_cols.length() {
    if rel_cols[i] == Wildcard && i < select_cids.length() {
      wc_indices.push(i)
    }
  }
  if wc_indices.length() == 1 {
    self.link_to_cid(
      owner_node,
      select_cids[wc_indices[0]],
      projected_col,
      Direct,
      0,
      inner_pid,
      inner_epoch,
      via_tref_id,
      via_tref_alias,
    )
  } else if wc_indices.length() > 1 {
    if projected_col is Some(_) {
      self.mark_node_incomplete(owner_node)
    }
    for widx in wc_indices {
      self.link_to_cid(
        owner_node,
        select_cids[widx],
        None,
        Direct,
        0,
        inner_pid,
        inner_epoch,
        via_tref_id,
        via_tref_alias,
      )
    }
  } else if !select_cids.is_empty() {
    self.mark_node_incomplete(owner_node)
    for scid in select_cids {
      self.link_to_cid(
        owner_node,
        scid,
        None,
        Direct,
        0,
        inner_pid,
        inner_epoch,
        via_tref_id,
        via_tref_alias,
      )
    }
  } else {
    self.mark_node_incomplete(owner_node)
  }
}

///|
/// Return the base (non-materialized) column count of `tref`, matching its
/// target `TableDecl.relation.columns.length()` when available.
fn Analyzer::tref_base_len(self : Analyzer, tref : @rq.TableRef) -> Int32 {
  match self.table_decl_by_id.get(tref.source) {
    Some(decl) => decl.relation.columns.length()
    None => tref.columns.length()
  }
}

///|
/// Return true iff `cid` is the `TableWildcard` of `loop_tid`'s own `self_ref`.
fn Analyzer::is_loop_self_wildcard(
  self : Analyzer,
  cid : Int32,
  loop_tid : Int32,
) -> Bool {
  match self.table_decl_by_id.get(loop_tid) {
    Some(decl) =>
      match decl.relation.kind {
        Loop(_, self_ref, _) =>
          match self.col_meta_by_id.get(cid) {
            Some(meta) =>
              match meta.origin {
                TableWildcard(tid, tref_id) =>
                  tid == loop_tid && tref_id == self_ref.id
                _ => false
              }
            None => false
          }
        _ => false
      }
    None => false
  }
}

///|
/// Link a named column `cname` into a `Loop` declaration's `step` final `Select`
/// (preferring a unique explicit `Single(Some(cname))` slot before falling back
/// to a unique `Wildcard` slot in `step`).
fn Analyzer::link_loop_step_by_name(
  self : Analyzer,
  owner_node : Int32,
  decl : @rq.TableDecl,
  step : Array[@rq.Transform],
  cname : String,
  via_tref_id : Int32?,
  via_tref_alias : String?,
) -> Unit {
  let loop_mask = tag_bit(Looped)
  let loop_cols = decl.relation.columns
  let (step_pid, step_epoch) = match self.table_final_epoch.get(decl.id) {
    Some(pair) => pair
    None => (-1, 0)
  }
  match last_select_cids(step) {
    None => self.mark_node_incomplete(owner_node)
    Some(step_cids) => {
      let named_matches : Array[Int32] = []
      let wc_matches : Array[Int32] = []
      for i in 0..<step_cids.length() {
        let scid = step_cids[i]
        let is_wc = if i < loop_cols.length() {
          loop_cols[i] == Wildcard
        } else {
          self.is_wildcard_cid(scid)
        }
        if is_wc {
          wc_matches.push(scid)
        } else {
          let slot_name : String? = if i < loop_cols.length() {
            match loop_cols[i] {
              Single(Some(n)) => Some(n)
              _ =>
                match self.col_meta_by_id.get(scid) {
                  Some(m) => m.name
                  None => None
                }
            }
          } else {
            match self.col_meta_by_id.get(scid) {
              Some(m) => m.name
              None => None
            }
          }
          match slot_name {
            Some(n) if n == cname => named_matches.push(scid)
            _ => ()
          }
        }
      }
      if named_matches.length() == 1 {
        self.link_to_cid(
          owner_node,
          named_matches[0],
          None,
          Direct,
          loop_mask,
          step_pid,
          step_epoch,
          via_tref_id,
          via_tref_alias,
        )
      } else if named_matches.length() > 1 {
        self.mark_node_incomplete(owner_node)
        for mcid in named_matches {
          self.link_to_cid(
            owner_node,
            mcid,
            None,
            Direct,
            loop_mask,
            step_pid,
            step_epoch,
            via_tref_id,
            via_tref_alias,
          )
        }
      } else if wc_matches.length() == 1 {
        self.link_to_cid(
          owner_node,
          wc_matches[0],
          Some(cname),
          Direct,
          loop_mask,
          step_pid,
          step_epoch,
          via_tref_id,
          via_tref_alias,
        )
      } else if wc_matches.length() > 1 {
        self.mark_node_incomplete(owner_node)
        for wcid in wc_matches {
          self.link_to_cid(
            owner_node,
            wcid,
            None,
            Direct,
            loop_mask,
            step_pid,
            step_epoch,
            via_tref_id,
            via_tref_alias,
          )
        }
      } else {
        self.mark_node_incomplete(owner_node)
      }
    }
  }
}

///|
/// Resolve a column slot inside a `TableDecl` with `RelationKind::Loop(initial, self_ref, step)`.
/// Distinguishes `self_ref` slots (mirrored from `initial`), loop output slots (`loop_rel.columns`),
/// and appended wildcard-materialized named columns.
fn Analyzer::expand_loop_table_slot(
  self : Analyzer,
  owner_node : Int32,
  decl : @rq.TableDecl,
  initial : @rq.TableRef,
  self_ref : @rq.TableRef,
  step : Array[@rq.Transform],
  tref_id : Int32,
  slot_idx_opt : Int32?,
  explicit_col_name : String?,
  is_wildcard_ref : Bool,
  projected_col : String?,
  via_tref_id : Int32?,
  via_tref_alias : String?,
) -> Unit {
  let step_select_opt = last_select_cids(step)
  let (step_pid, step_epoch) = match self.table_final_epoch.get(decl.id) {
    Some(pair) => pair
    None => (-1, 0)
  }
  let loop_mask = tag_bit(Looped)
  let is_self = tref_id == self_ref.id
  let init_base_len = self.tref_base_len(initial)
  let loop_cols = decl.relation.columns

  // Helper: link a named column to the `initial` arm (either unique explicit match or unique wildcard).
  let link_init_by_name = fn(cname : String) {
    let single_matches : Array[Int32] = []
    let wc_matches : Array[Int32] = []
    let limit = if init_base_len < initial.columns.length() {
      init_base_len
    } else {
      initial.columns.length()
    }
    for i in 0..<limit {
      let (rc, icid) = initial.columns[i]
      match rc {
        Single(Some(n)) if n == cname => single_matches.push(icid)
        Wildcard => wc_matches.push(icid)
        _ => ()
      }
    }
    if single_matches.length() == 1 {
      self.link_to_cid(
        owner_node,
        single_matches[0],
        None,
        Direct,
        loop_mask,
        -1,
        0,
        via_tref_id,
        via_tref_alias,
      )
    } else if wc_matches.length() == 1 {
      self.link_to_cid(
        owner_node,
        wc_matches[0],
        Some(cname),
        Direct,
        loop_mask,
        -1,
        0,
        via_tref_id,
        via_tref_alias,
      )
    } else if wc_matches.length() > 1 {
      self.mark_node_incomplete(owner_node)
      for wcid in wc_matches {
        self.link_to_cid(
          owner_node,
          wcid,
          None,
          Direct,
          loop_mask,
          -1,
          0,
          via_tref_id,
          via_tref_alias,
        )
      }
    } else {
      self.mark_node_incomplete(owner_node)
    }
  }

  // Helper: link a named column to the `step` arm via `loop_rel.columns` / `step_select_cids`.
  let link_step_by_name = fn(cname : String) {
    self.link_loop_step_by_name(
      owner_node, decl, step, cname, via_tref_id, via_tref_alias,
    )
  }

  // Case 1: Self-reference inside `step` (`self_ref` mirrors `initial_frame`).
  if is_self {
    match slot_idx_opt {
      Some(idx) if idx >= 0 && idx < init_base_len => {
        // Base slot of `self_ref` aligns 1-to-1 with `initial.columns[idx]`.
        if idx < initial.columns.length() {
          let (init_rc, init_cid) = initial.columns[idx]
          let pass_proj = match init_rc {
            Wildcard => projected_col
            Single(_) => None
          }
          // For `Wildcard` + `projected_col = Some(cname)`, respect any explicit
          // `Single(Some(cname))` shadowing in `initial` before drilling into `init_wc`.
          match (init_rc, projected_col) {
            (Wildcard, Some(cname)) if !cname.is_empty() =>
              link_init_by_name(cname)
            _ =>
              self.link_to_cid(
                owner_node,
                init_cid,
                pass_proj,
                Direct,
                loop_mask,
                -1,
                0,
                via_tref_id,
                via_tref_alias,
              )
          }
          // Step branch:
          // - When projecting a named column through `self_ref`'s `Wildcard`
          //   (e.g. CTE-wrapped open `Loop` with `derive`), resolve by name in `step`
          //   directly instead of short-circuiting on `LoopCol(init_wc, self_wc)`.
          match (init_rc, projected_col) {
            (Wildcard, Some(cname)) if !cname.is_empty() => {
              link_step_by_name(cname)
              return
            }
            _ => ()
          }
          // Otherwise prefer `LoopCol(init_cid, step_cid)` from `loop_tref`,
          // except when `step_cid` is `self_ref`'s fallback `TableWildcard` for a
          // named `Single` initial slot (resolve that named column in `step` directly).
          let mut linked_step = false
          match self.loop_trefs_by_tid.get(decl.id) {
            Some(ltref_ids) =>
              for ltid in ltref_ids {
                match self.tref_by_id.get(ltid) {
                  Some(ltref) =>
                    for pair in ltref.columns {
                      let (_, lcid) = pair
                      match self.col_meta_by_id.get(lcid) {
                        Some(lmeta) =>
                          match lmeta.origin {
                            LoopCol(ic, sc) if ic == init_cid =>
                              match
                                (
                                  init_rc,
                                  self.is_loop_self_wildcard(sc, decl.id),
                                ) {
                                (Single(Some(cname)), true) if !cname.is_empty() => {
                                  link_step_by_name(cname)
                                  linked_step = true
                                }
                                _ => {
                                  let sp_proj = if self.is_wildcard_cid(sc) {
                                    pass_proj
                                  } else {
                                    None
                                  }
                                  self.link_to_cid(
                                    owner_node,
                                    sc,
                                    sp_proj,
                                    Direct,
                                    loop_mask,
                                    step_pid,
                                    step_epoch,
                                    via_tref_id,
                                    via_tref_alias,
                                  )
                                  linked_step = true
                                }
                              }
                            _ => ()
                          }
                        None => ()
                      }
                    }
                  None => ()
                }
              }
            None => ()
          }
          if !linked_step {
            match (step_select_opt, init_rc, projected_col) {
              (_, Wildcard, Some(cname)) => link_step_by_name(cname)
              (_, Single(Some(cname)), _) if !cname.is_empty() =>
                link_step_by_name(cname)
              (Some(step_cids), _, _) if idx < step_cids.length() => {
                let sc = step_cids[idx]
                let sp_proj = if self.is_wildcard_cid(sc) {
                  pass_proj
                } else {
                  None
                }
                self.link_to_cid(
                  owner_node,
                  sc,
                  sp_proj,
                  Direct,
                  loop_mask,
                  step_pid,
                  step_epoch,
                  via_tref_id,
                  via_tref_alias,
                )
              }
              _ => self.mark_node_incomplete(owner_node)
            }
          }
        } else {
          self.mark_node_incomplete(owner_node)
        }
        return
      }
      _ => {
        // Materialized named column appended onto `self_ref` (`idx >= init_base_len`).
        let cname_opt = match projected_col {
          Some(_) => projected_col
          None => explicit_col_name
        }
        match cname_opt {
          Some(cname) if !cname.is_empty() => {
            link_init_by_name(cname)
            link_step_by_name(cname)
          }
          _ => self.mark_node_incomplete(owner_node)
        }
        return
      }
    }
  }

  // Case 2: Non-self external `TableRef` pointing directly at a `Loop` `TableDecl`
  //         (e.g. hand-crafted RQ without `LoopCol` origins).
  match slot_idx_opt {
    Some(idx) if idx >= 0 && idx < loop_cols.length() => {
      let is_wc = loop_cols[idx] == Wildcard
      let pass_proj = if is_wc { projected_col } else { None }
      if idx < init_base_len && idx < initial.columns.length() {
        let (irc, icid) = initial.columns[idx]
        let iproj = if irc == Wildcard { pass_proj } else { None }
        self.link_to_cid(
          owner_node,
          icid,
          iproj,
          Direct,
          loop_mask,
          -1,
          0,
          via_tref_id,
          via_tref_alias,
        )
      } else {
        // Open initial paired with wider closed step -> fall back to unique wildcard of initial if any.
        let init_wcs : Array[Int32] = []
        for i in 0..<init_base_len {
          if i < initial.columns.length() && initial.columns[i].0 == Wildcard {
            init_wcs.push(initial.columns[i].1)
          }
        }
        if init_wcs.length() == 1 {
          self.link_to_cid(
            owner_node,
            init_wcs[0],
            None,
            Direct,
            loop_mask,
            -1,
            0,
            via_tref_id,
            via_tref_alias,
          )
        } else {
          self.mark_node_incomplete(owner_node)
        }
      }
      match step_select_opt {
        Some(step_cids) if idx < step_cids.length() => {
          let sc = step_cids[idx]
          let sproj = if self.is_wildcard_cid(sc) { pass_proj } else { None }
          self.link_to_cid(
            owner_node,
            sc,
            sproj,
            Direct,
            loop_mask,
            step_pid,
            step_epoch,
            via_tref_id,
            via_tref_alias,
          )
        }
        _ => self.mark_node_incomplete(owner_node)
      }
      return
    }
    _ => ()
  }
  let cname_opt = match projected_col {
    Some(_) => projected_col
    None => if is_wildcard_ref { None } else { explicit_col_name }
  }
  match cname_opt {
    Some(cname) if !cname.is_empty() => {
      link_init_by_name(cname)
      link_step_by_name(cname)
    }
    _ => self.mark_node_incomplete(owner_node)
  }
}

///|
fn Analyzer::expand_table_origin(
  self : Analyzer,
  owner_node : Int32,
  cid : Int32,
  table_id : Int32,
  tref_id : Int32,
  explicit_col_name : String?,
  is_wildcard_ref : Bool,
  projected_col : String?,
) -> Unit {
  let tref_opt = self.tref_by_id.get(tref_id)
  let tref_alias : String? = match tref_opt {
    Some(t) => t.name
    None => None
  }
  let slot_idx_opt : Int32? = match self.cid_tref_slot.get(cid) {
    Some((recorded_tref, idx)) if recorded_tref == tref_id => Some(idx)
    _ =>
      match tref_opt {
        Some(tref) => {
          let mut found : Int32? = None
          for i in 0..<tref.columns.length() {
            if tref.columns[i].1 == cid {
              found = Some(i)
              break
            }
          }
          found
        }
        None => None
      }
  }
  let decl = match self.table_decl_by_id.get(table_id) {
    Some(d) => d
    None => {
      self.mark_node_incomplete(owner_node)
      return
    }
  }
  let via_tref_id = Some(tref_id)
  let via_tref_alias = match tref_alias {
    Some(_) => tref_alias
    None => decl.name
  }
  match decl.relation.kind {
    ExternRef(path) => {
      let (col_opt, is_wc) : (String?, Bool) = if is_wildcard_ref {
        match projected_col {
          Some(c) if !c.is_empty() => (Some(c), false)
          _ => (None, true)
        }
      } else {
        match projected_col {
          Some(c) if !c.is_empty() => (Some(c), false)
          _ => (explicit_col_name, false)
        }
      }
      let src_node = self.get_or_create_source_node(
        ExternTable,
        Some(table_id),
        Some(tref_id),
        path,
        via_tref_alias,
        col_opt,
        is_wc,
      )
      self.add_edge(
        owner_node,
        src_node,
        Direct,
        0,
        via_tref_id,
        via_tref_alias,
      )
    }
    Literal(col_names, rows) => {
      let target_name = match projected_col {
        Some(_) => projected_col
        None => if is_wildcard_ref { None } else { explicit_col_name }
      }
      self.expand_literal_slot(
        owner_node,
        Some(table_id),
        Some(tref_id),
        via_tref_alias,
        col_names,
        rows,
        if is_wildcard_ref {
          None
        } else {
          slot_idx_opt
        },
        target_name,
        via_tref_id,
        via_tref_alias,
      )
    }
    SString(parts) => {
      let (col_opt, is_wc) : (String?, Bool) = if is_wildcard_ref {
        match projected_col {
          Some(c) if !c.is_empty() => (Some(c), false)
          _ => (None, true)
        }
      } else {
        match projected_col {
          Some(c) if !c.is_empty() => (Some(c), false)
          _ => (explicit_col_name, false)
        }
      }
      self.mark_node_opaque(owner_node)
      let src_node = self.get_or_create_source_node(
        SStringRelation,
        Some(table_id),
        Some(tref_id),
        [],
        via_tref_alias,
        col_opt,
        is_wc,
      )
      self.add_edge(
        owner_node,
        src_node,
        Direct,
        tag_bit(SStringOpaque),
        via_tref_id,
        via_tref_alias,
      )
      self.attach_interp_parts(
        owner_node,
        parts,
        Direct,
        tag_bit(SStringOpaque),
        -1,
        0,
      )
    }
    Pipeline(transforms) =>
      self.expand_pipeline_table_slot(
        owner_node, decl, transforms, slot_idx_opt, explicit_col_name, is_wildcard_ref,
        projected_col, via_tref_id, via_tref_alias,
      )
    Loop(initial, self_ref, step) =>
      self.expand_loop_table_slot(
        owner_node, decl, initial, self_ref, step, tref_id, slot_idx_opt, explicit_col_name,
        is_wildcard_ref, projected_col, via_tref_id, via_tref_alias,
      )
  }
}

///|
fn Analyzer::expand_col_state(
  self : Analyzer,
  node_id : Int32,
  cid : Int32,
  projected_col : String?,
) -> Unit {
  self.stats.expanded_col_states += 1
  let meta = match self.col_meta_by_id.get(cid) {
    Some(m) => m
    None => {
      self.mark_node_incomplete(node_id)
      return
    }
  }
  match meta.origin {
    TableColumn(table_id, tref_id, col_name) => {
      let col_opt : String? = if col_name.is_empty() {
        meta.name
      } else {
        Some(col_name)
      }
      self.expand_table_origin(
        node_id, cid, table_id, tref_id, col_opt, false, projected_col,
      )
    }
    TableWildcard(table_id, tref_id) =>
      self.expand_table_origin(
        node_id,
        cid,
        table_id,
        tref_id,
        None,
        true,
        projected_col,
      )
    Computed(origin_expr, compute_kind) => {
      let comp_opt = self.compute_by_cid.get(cid)
      let expr = match comp_opt {
        Some(c) => c.expr
        None => origin_expr
      }
      let win_opt = match comp_opt {
        Some(c) => c.window
        None => None
      }
      let is_agg = match comp_opt {
        Some(c) => c.is_aggregation
        None => compute_kind == Aggregated
      }
      let is_bare_rename = match (expr.kind, win_opt, is_agg, compute_kind) {
        (ColumnRef(_), None, false, Derived) => true
        _ => false
      }
      let step_mask : Int32 = if is_bare_rename {
        0
      } else {
        match compute_kind {
          Derived =>
            if win_opt is Some(_) {
              tag_bit(Windowed)
            } else if is_agg {
              tag_bit(Aggregated)
            } else {
              tag_bit(Derived)
            }
          Aggregated => tag_bit(Aggregated)
          Windowed => tag_bit(Windowed)
        }
      }
      if step_mask != 0 {
        let prev = match self.node_local_transforms.get(node_id) {
          Some(m) => m
          None => 0
        }
        self.node_local_transforms.set(node_id, prev | step_mask)
      }
      let (caller_pid, caller_epoch) = match self.cid_def_epoch.get(cid) {
        Some(pair) => pair
        None => (-1, 0)
      }
      let rowset_opt = self.compute_rowset.get(cid)
      self.attach_expr_deps(
        node_id,
        expr,
        Direct,
        step_mask,
        caller_pid,
        caller_epoch,
        rowset_opt,
      )
      match win_opt {
        Some(win) => {
          let win_mask = tag_bit(Windowed)
          for pcid in win.partition {
            self.link_to_cid(
              node_id,
              pcid,
              None,
              WindowContext,
              win_mask,
              caller_pid,
              caller_epoch,
              None,
              None,
            )
          }
          for cs in win.sort {
            self.link_to_cid(
              node_id,
              cs.column,
              None,
              WindowContext,
              win_mask,
              caller_pid,
              caller_epoch,
              None,
              None,
            )
          }
          match win.frame {
            Some(frame) => {
              match frame.start {
                Some(se) =>
                  self.attach_expr_deps(
                    node_id,
                    se,
                    WindowContext,
                    win_mask,
                    caller_pid,
                    caller_epoch,
                    None,
                  )
                None => ()
              }
              match frame.end {
                Some(ee) =>
                  self.attach_expr_deps(
                    node_id,
                    ee,
                    WindowContext,
                    win_mask,
                    caller_pid,
                    caller_epoch,
                    None,
                  )
                None => ()
              }
            }
            None => ()
          }
        }
        None => ()
      }
    }
    SetOp(kind, left_cid, right_cid) => {
      let set_mask = tag_bit(SetOp)
      self.add_node_transform(node_id, SetOp)
      let (caller_pid, caller_epoch) = match self.cid_epoch_info(cid) {
        Some(pair) => pair
        None => (-1, 0)
      }
      let left_proj = if self.is_wildcard_cid(left_cid) {
        projected_col
      } else {
        None
      }
      self.link_to_cid(
        node_id,
        left_cid,
        left_proj,
        Direct,
        set_mask,
        caller_pid,
        caller_epoch,
        None,
        None,
      )
      match kind {
        Append =>
          // In `UNION ALL`, a wildcard right branch matches the left branch by
          // position rather than column name, so never project a name onto a
          // positional `*` right arm.
          self.link_to_cid(
            node_id,
            right_cid,
            None,
            Direct,
            set_mask,
            caller_pid,
            caller_epoch,
            None,
            None,
          )
        Remove | Intersect =>
          // Output values of `remove`/`intersect` come from the left arm;
          // all matching left/right columns are recorded in `predicate_sources`.
          ()
      }
    }
    LoopCol(init_cid, step_cid) => {
      let loop_mask = tag_bit(Looped)
      self.add_node_transform(node_id, Looped)
      let init_proj = if self.is_wildcard_cid(init_cid) {
        projected_col
      } else {
        None
      }
      self.link_to_cid(
        node_id,
        init_cid,
        init_proj,
        Direct,
        loop_mask,
        -1,
        0,
        None,
        None,
      )
      // Locate the owning `Loop` `TableDecl` (from `loop_tref` or from `step_cid`'s `self_ref`).
      let loop_tid_opt : Int32? = match self.cid_tref_slot.get(cid) {
        Some((ltref_id, _)) =>
          match self.tref_by_id.get(ltref_id) {
            Some(ltref) => Some(ltref.source)
            None => None
          }
        None =>
          match self.col_meta_by_id.get(step_cid) {
            Some(smeta) =>
              match smeta.origin {
                TableWildcard(tid, _) if self.is_loop_self_wildcard(
                    step_cid, tid,
                  ) => Some(tid)
                _ => None
              }
            None => None
          }
      }
      // If `step_cid` is the `Loop`'s fallback `self_ref` `TableWildcard` and we have a
      // concrete column name (either `projected_col` for CTE-wrapped open loop, or `meta.name`
      // for open initial with a derived column), resolve that named column directly in `step`'s
      // final `Select` (so `derive` columns in `step` are traced without leaking `initial.*`).
      let target_step_name : String? = match projected_col {
        Some(n) if !n.is_empty() => Some(n)
        _ =>
          match meta.name {
            Some(n) if !n.is_empty() => Some(n)
            _ => None
          }
      }
      let mut resolved_step_via_name = false
      match (loop_tid_opt, target_step_name) {
        (Some(ltid), Some(cname)) if self.is_loop_self_wildcard(step_cid, ltid) =>
          match self.table_decl_by_id.get(ltid) {
            Some(ldecl) =>
              match ldecl.relation.kind {
                Loop(_, _, step_trs) => {
                  self.link_loop_step_by_name(
                    node_id,
                    ldecl,
                    step_trs,
                    cname,
                    None,
                    None,
                  )
                  resolved_step_via_name = true
                }
                _ => ()
              }
            None => ()
          }
        _ => ()
      }
      if !resolved_step_via_name {
        let step_proj = if self.is_wildcard_cid(step_cid) {
          projected_col
        } else {
          None
        }
        let (step_pid, step_epoch) = match loop_tid_opt {
          Some(ltid) =>
            match self.table_final_epoch.get(ltid) {
              Some(pair) => pair
              None => (-1, 0)
            }
          None => (-1, 0)
        }
        self.link_to_cid(
          node_id,
          step_cid,
          step_proj,
          Direct,
          loop_mask,
          step_pid,
          step_epoch,
          None,
          None,
        )
      }
    }
  }
}

///|
fn Analyzer::expand_rowset_ref(
  self : Analyzer,
  rs_node : Int32,
  tref_id : Int32,
  edge_mask : Int32,
) -> Unit {
  let tref = match self.tref_by_id.get(tref_id) {
    Some(t) => t
    None => {
      self.mark_node_incomplete(rs_node)
      return
    }
  }
  let decl = match self.table_decl_by_id.get(tref.source) {
    Some(d) => d
    None => {
      self.mark_node_incomplete(rs_node)
      return
    }
  }
  let via_tref_id = Some(tref_id)
  let via_tref_alias = match tref.name {
    Some(_) => tref.name
    None => decl.name
  }
  match decl.relation.kind {
    ExternRef(path) => {
      let src_node = self.get_or_create_source_node(
        ExternTable,
        Some(decl.id),
        Some(tref_id),
        path,
        via_tref_alias,
        None,
        true,
      )
      self.add_edge(
        rs_node,
        src_node,
        RelationLevel,
        edge_mask,
        via_tref_id,
        via_tref_alias,
      )
    }
    Literal(_, _) => {
      let src_node = self.get_or_create_source_node(
        InlineLiteral,
        Some(decl.id),
        Some(tref_id),
        [],
        via_tref_alias,
        None,
        true,
      )
      self.add_edge(
        rs_node,
        src_node,
        RelationLevel,
        edge_mask,
        via_tref_id,
        via_tref_alias,
      )
    }
    SString(parts) => {
      self.mark_node_opaque(rs_node)
      let src_node = self.get_or_create_source_node(
        SStringRelation,
        Some(decl.id),
        Some(tref_id),
        [],
        via_tref_alias,
        None,
        true,
      )
      self.add_edge(
        rs_node,
        src_node,
        RelationLevel,
        edge_mask | tag_bit(SStringOpaque),
        via_tref_id,
        via_tref_alias,
      )
      self.attach_interp_parts(
        rs_node,
        parts,
        RelationLevel,
        edge_mask | tag_bit(SStringOpaque),
        -1,
        0,
      )
    }
    Pipeline(_) =>
      match self.table_final_rowset.get(decl.id) {
        Some(inner_rs) => {
          let inner_node = self.get_or_create_rowset_node(inner_rs)
          self.add_edge(
            rs_node,
            inner_node,
            RelationLevel,
            edge_mask,
            via_tref_id,
            via_tref_alias,
          )
        }
        None => self.mark_node_incomplete(rs_node)
      }
    Loop(initial, _self_ref, _) => {
      // Pure iterative expansion via shared `RowsetNode` worklist entries (no recursion),
      // and never early-return on `self_ref` so relation-level calls inside `step`
      // (e.g. `filter (row_number this) < 5` or `join b | derive { rn = row_number this }`)
      // still trace through `initial` and `step` while `expanded_nodes` breaks cycles in O(1).
      let loop_mask = edge_mask | tag_bit(Looped)
      let init_rs = self.get_or_create_tref_rowset_id(initial.id)
      let init_node = self.get_or_create_rowset_node(init_rs)
      self.add_edge(
        rs_node,
        init_node,
        RelationLevel,
        loop_mask,
        via_tref_id,
        via_tref_alias,
      )
      match self.table_final_rowset.get(decl.id) {
        Some(step_rs) => {
          let step_node = self.get_or_create_rowset_node(step_rs)
          self.add_edge(
            rs_node,
            step_node,
            RelationLevel,
            loop_mask,
            via_tref_id,
            via_tref_alias,
          )
        }
        None => ()
      }
    }
  }
}

///|
fn Analyzer::expand_rowset_state(
  self : Analyzer,
  rs_node : Int32,
  rowset_id : Int32,
) -> Unit {
  self.stats.expanded_rowset_states += 1
  if rowset_id < 0 || rowset_id >= self.rowsets.length() {
    self.mark_node_incomplete(rs_node)
    return
  }
  match self.rowsets[rowset_id] {
    FromRef(tref_id) => self.expand_rowset_ref(rs_node, tref_id, 0)
    JoinWith(prev_opt, right_tref_id) => {
      let join_mask = tag_bit(Joined)
      match prev_opt {
        Some(prev_rs) => {
          let prev_node = self.get_or_create_rowset_node(prev_rs)
          self.add_edge(
            rs_node,
            prev_node,
            RelationLevel,
            join_mask,
            None,
            None,
          )
        }
        None => ()
      }
      self.expand_rowset_ref(rs_node, right_tref_id, join_mask)
    }
    SetOpWith(prev_opt, _kind, bottom_tref_id) => {
      let set_mask = tag_bit(SetOp)
      match prev_opt {
        Some(prev_rs) => {
          let prev_node = self.get_or_create_rowset_node(prev_rs)
          self.add_edge(rs_node, prev_node, RelationLevel, set_mask, None, None)
        }
        None => ()
      }
      self.expand_rowset_ref(rs_node, bottom_tref_id, set_mask)
    }
  }
}

///|
/// Drain the iterative expansion worklist until all reachable graph nodes are expanded
/// or the traversal safety budget is exhausted.
fn Analyzer::drain_worklist(self : Analyzer) -> Unit {
  while !self.worklist.is_empty() && !self.budget_exceeded {
    match self.worklist.pop() {
      None => break
      Some(ColState(node_id, cid, projected_col)) =>
        self.expand_col_state(node_id, cid, projected_col)
      Some(RowsetState(node_id, rs_id)) =>
        self.expand_rowset_state(node_id, rs_id)
    }
  }
}

///|
/// Detect malformed graph anomalies iteratively in O(V + E):
/// 1. Any directed cycle composed solely of non-`Looped` edges (invalid in resolved PRQL),
///    marking all nodes on or reaching that cycle as incomplete.
/// 2. Any `RelationInput` rowset node that cannot reach any leaf `SourceColumn`
///    (e.g. a malformed cyclic `Loop.initial` with no base table).
fn Analyzer::mark_graph_anomalies(self : Analyzer) -> Unit {
  let n = self.nodes.length()
  if n == 0 {
    return
  }
  let color : Array[Int32] = Array::make(n, 0)
  let in_bad_cycle : Array[Bool] = Array::make(n, false)
  let dfs_node : Array[Int32] = []
  let dfs_edge_pos : Array[Int32] = []
  for start in 0..<n {
    if color[start] != 0 {
      continue
    }
    color[start] = 1
    dfs_node.push(start)
    dfs_edge_pos.push(0)
    while !dfs_node.is_empty() {
      let top_idx = dfs_node.length() - 1
      let u = dfs_node[top_idx]
      let pos = dfs_edge_pos[top_idx]
      let out_edges = self.adj[u]
      if pos < out_edges.length() {
        dfs_edge_pos[top_idx] = pos + 1
        let edge = self.edges[out_edges[pos]]
        if edge.transforms.contains(Looped) {
          continue
        }
        let v = edge.to_node
        if color[v] == 1 || in_bad_cycle[v] {
          in_bad_cycle[u] = true
          in_bad_cycle[v] = true
        } else if color[v] == 0 {
          color[v] = 1
          dfs_node.push(v)
          dfs_edge_pos.push(0)
        }
      } else {
        color[u] = 2
        let _ = dfs_node.pop()
        let _ = dfs_edge_pos.pop()
        if in_bad_cycle[u] {
          self.mark_node_incomplete(u)
          if !dfs_node.is_empty() {
            in_bad_cycle[dfs_node[dfs_node.length() - 1]] = true
          }
        }
      }
    }
  }
  let rev_adj : Array[Array[Int32]] = []
  for _ in 0..<n {
    rev_adj.push([])
  }
  for edge in self.edges {
    rev_adj[edge.to_node].push(edge.from_node)
  }
  let reaches_source : Array[Bool] = Array::make(n, false)
  let q : Array[Int32] = []
  for i in 0..<n {
    if self.nodes[i].kind == SourceColumn {
      reaches_source[i] = true
      q.push(i)
    }
  }
  let mut head : Int32 = 0
  while head < q.length() {
    let cur = q[head]
    head += 1
    for prev in rev_adj[cur] {
      if !reaches_source[prev] {
        reaches_source[prev] = true
        q.push(prev)
      }
    }
  }
  for i in 0..<n {
    if self.nodes[i].kind == RelationInput && !reaches_source[i] {
      self.mark_node_incomplete(i)
    }
  }
}

///|
fn source_ref_dedup_key(node : LineageNode) -> String {
  let sk = match node.source_kind {
    Some(k) => k.as_str()
    None => "unknown"
  }
  "\{sk}:\{opt_int_key(node.table_id)}:\{opt_int_key(node.table_ref_id)}:\{path_key(node.table_path)}:\{opt_str_key(node.name)}:\{node.is_wildcard}"
}

///|
fn node_to_source_ref(node : LineageNode, role : DependencyRole) -> SourceRef {
  let kind = match node.source_kind {
    Some(k) => k
    None => ExternTable
  }
  {
    kind,
    table_id: node.table_id,
    table_ref_id: node.table_ref_id,
    table_path: node.table_path,
    table_alias: node.table_alias,
    column: if node.is_wildcard {
      None
    } else {
      node.name
    },
    is_wildcard: node.is_wildcard,
    role,
  }
}

///|
/// Iteratively traverse the shared graph from `seed_nodes` and aggregate
/// deduplicated `SourceRef`s, `TransformTag`s, `params`, opacity, and completeness.
fn Analyzer::summarize_from_seeds(
  self : Analyzer,
  seed_nodes : Array[Int32],
  initial_role : DependencyRole,
  fixed_output_role : DependencyRole?,
) -> (Array[SourceRef], Array[TransformTag], Array[String], Bool, Bool) {
  let sources : Array[SourceRef] = []
  let source_idx : Map[String, Int32] = Map([])
  let mut transforms_mask : Int32 = 0
  let params : Array[String] = []
  let seen_params : Map[String, Bool] = Map([])
  let mut is_opaque = false
  let mut is_incomplete = false
  let visited : Map[Int32, Bool] = Map([])
  let stack : Array[(Int32, DependencyRole)] = []
  let mut i = seed_nodes.length() - 1
  while i >= 0 {
    if !self.charge_budget(1) {
      is_incomplete = true
      break
    }
    stack.push((seed_nodes[i], initial_role))
    i -= 1
  }
  while !stack.is_empty() {
    if self.budget_exceeded {
      is_incomplete = true
      break
    }
    match stack.pop() {
      None => break
      Some((nid, cur_role)) => {
        let visit_key = nid * 4 + role_id(cur_role)
        if visited.contains(visit_key) {
          continue
        }
        visited.set(visit_key, true)
        self.stats.summary_visits += 1
        match self.node_local_transforms.get(nid) {
          Some(m) => transforms_mask = transforms_mask | m
          None => ()
        }
        match self.node_local_params.get(nid) {
          Some(p_arr) =>
            for p in p_arr {
              if !seen_params.contains(p) {
                seen_params.set(p, true)
                params.push(p)
              }
            }
          None => ()
        }
        if self.node_local_opaque.contains(nid) {
          is_opaque = true
        }
        if self.node_local_incomplete.contains(nid) {
          is_incomplete = true
        }
        let node = self.nodes[nid]
        if node.kind == SourceColumn {
          let eff_role = match fixed_output_role {
            Some(r) => r
            None => cur_role
          }
          let skey = source_ref_dedup_key(node)
          match source_idx.get(skey) {
            Some(existing_i) =>
              if role_rank(eff_role) > role_rank(sources[existing_i].role) {
                sources[existing_i] = node_to_source_ref(node, eff_role)
              }
            None => {
              let idx = sources.length()
              source_idx.set(skey, idx)
              sources.push(node_to_source_ref(node, eff_role))
            }
          }
        }
        let out_edges = self.adj[nid]
        let mut ei = out_edges.length() - 1
        while ei >= 0 {
          let edge = self.edges[out_edges[ei]]
          transforms_mask = transforms_mask | tags_to_mask(edge.transforms)
          if edge.transforms.contains(SStringOpaque) {
            is_opaque = true
          }
          let next_role = combine_role(cur_role, edge.role)
          if !self.charge_budget(1) {
            is_incomplete = true
            break
          }
          stack.push((edge.to_node, next_role))
          ei -= 1
        }
      }
    }
  }
  if (transforms_mask & tag_bit(SStringOpaque)) != 0 {
    is_opaque = true
  }
  (sources, mask_to_tags(transforms_mask), params, is_opaque, is_incomplete)
}

///|
fn Analyzer::run(self : Analyzer) -> QueryLineage {
  if !lineage_query_within_budget(self.query) {
    self.budget_exceeded = true
    return empty_incomplete_lineage(self.query)
  }
  let (root_pid, root_epoch, _root_rs) = self.build_index()
  let mut query_incomplete = false
  let output_specs : Array[(Int32, Int32, Int32?, String?, Bool, @syntax.Span)] = []
  let rel = self.query.relation
  match rel.kind {
    Pipeline(transforms) =>
      match last_select_cids(transforms) {
        None => {
          query_incomplete = true
          for i in 0..<rel.columns.length() {
            let (name, is_wc) = match rel.columns[i] {
              Single(n) => (n, false)
              Wildcard => (None, true)
            }
            let out_nid = self.get_or_create_output_node(i, None, name, is_wc)
            self.mark_node_incomplete(out_nid)
            output_specs.push((i, out_nid, None, name, is_wc, rel.span))
          }
        }
        Some(select_cids) => {
          if select_cids.length() != rel.columns.length() {
            query_incomplete = true
          }
          let total = if select_cids.length() > rel.columns.length() {
            select_cids.length()
          } else {
            rel.columns.length()
          }
          for i in 0..<total {
            let cid_opt : Int32? = if i < select_cids.length() {
              Some(select_cids[i])
            } else {
              None
            }
            let (name, is_wc) : (String?, Bool) = if i < rel.columns.length() {
              match rel.columns[i] {
                Single(n) => (n, false)
                Wildcard => (None, true)
              }
            } else {
              match cid_opt {
                Some(c) =>
                  match self.col_meta_by_id.get(c) {
                    Some(m) => (m.name, self.is_wildcard_cid(c))
                    None => (None, false)
                  }
                None => (None, false)
              }
            }
            let col_span = match cid_opt {
              Some(c) =>
                match self.col_meta_by_id.get(c) {
                  Some(m) => m.span
                  None => rel.span
                }
              None => rel.span
            }
            let out_nid = self.get_or_create_output_node(
              i, cid_opt, name, is_wc,
            )
            if i >= select_cids.length() || i >= rel.columns.length() {
              self.mark_node_incomplete(out_nid)
            }
            match cid_opt {
              Some(c) =>
                self.link_to_cid(
                  out_nid,
                  c,
                  None,
                  Direct,
                  0,
                  root_pid,
                  root_epoch,
                  None,
                  None,
                )
              None => ()
            }
            output_specs.push((i, out_nid, cid_opt, name, is_wc, col_span))
          }
        }
      }
    ExternRef(path) => {
      let slots : Array[@rq.RelationColumn] = if rel.columns.is_empty() {
        [Wildcard]
      } else {
        rel.columns
      }
      for i in 0..<slots.length() {
        let (name, is_wc) = match slots[i] {
          Single(n) => (n, false)
          Wildcard => (None, true)
        }
        let out_nid = self.get_or_create_output_node(i, None, name, is_wc)
        let src_nid = self.get_or_create_source_node(
          ExternTable,
          None,
          None,
          path,
          None,
          name,
          is_wc,
        )
        self.add_edge(out_nid, src_nid, Direct, 0, None, None)
        output_specs.push((i, out_nid, None, name, is_wc, rel.span))
      }
    }
    Literal(col_names, rows) => {
      if !rel.columns.is_empty() && rel.columns.length() != col_names.length() {
        query_incomplete = true
      }
      let total = if col_names.length() >= rel.columns.length() {
        col_names.length()
      } else {
        rel.columns.length()
      }
      for i in 0..<total {
        let name : String? = if i < col_names.length() {
          Some(col_names[i])
        } else if i < rel.columns.length() {
          match rel.columns[i] {
            Single(n) => n
            Wildcard => None
          }
        } else {
          None
        }
        let out_nid = self.get_or_create_output_node(i, None, name, false)
        self.expand_literal_slot(
          out_nid,
          None,
          None,
          None,
          col_names,
          rows,
          Some(i),
          name,
          None,
          None,
        )
        output_specs.push((i, out_nid, None, name, false, rel.span))
      }
    }
    SString(parts) => {
      let slots : Array[@rq.RelationColumn] = if rel.columns.is_empty() {
        [Wildcard]
      } else {
        rel.columns
      }
      for i in 0..<slots.length() {
        let (name, is_wc) = match slots[i] {
          Single(n) => (n, false)
          Wildcard => (None, true)
        }
        let out_nid = self.get_or_create_output_node(i, None, name, is_wc)
        self.mark_node_opaque(out_nid)
        let src_nid = self.get_or_create_source_node(
          SStringRelation,
          None,
          None,
          [],
          None,
          name,
          is_wc,
        )
        self.add_edge(
          out_nid,
          src_nid,
          Direct,
          tag_bit(SStringOpaque),
          None,
          None,
        )
        self.attach_interp_parts(
          out_nid,
          parts,
          Direct,
          tag_bit(SStringOpaque),
          -1,
          0,
        )
        output_specs.push((i, out_nid, None, name, is_wc, rel.span))
      }
    }
    Loop(initial, _self_ref, step) => {
      let step_select_opt = last_select_cids(step)
      if step_select_opt is None {
        query_incomplete = true
      }
      let slots : Array[@rq.RelationColumn] = if rel.columns.is_empty() {
        [Wildcard]
      } else {
        rel.columns
      }
      let loop_mask = tag_bit(Looped)
      let init_base = self.tref_base_len(initial)
      for i in 0..<slots.length() {
        let (name, is_wc) = match slots[i] {
          Single(n) => (n, false)
          Wildcard => (None, true)
        }
        let out_nid = self.get_or_create_output_node(i, None, name, is_wc)
        self.add_node_transform(out_nid, Looped)
        if i < init_base && i < initial.columns.length() {
          self.link_to_cid(
            out_nid,
            initial.columns[i].1,
            None,
            Direct,
            loop_mask,
            -1,
            0,
            Some(initial.id),
            initial.name,
          )
        } else {
          let init_wcs : Array[Int32] = []
          for j in 0..<init_base {
            if j < initial.columns.length() && initial.columns[j].0 == Wildcard {
              init_wcs.push(initial.columns[j].1)
            }
          }
          if init_wcs.length() == 1 {
            self.link_to_cid(
              out_nid,
              init_wcs[0],
              None,
              Direct,
              loop_mask,
              -1,
              0,
              Some(initial.id),
              initial.name,
            )
          } else {
            self.mark_node_incomplete(out_nid)
          }
        }
        match step_select_opt {
          Some(scids) if i < scids.length() =>
            self.link_to_cid(
              out_nid,
              scids[i],
              None,
              Direct,
              loop_mask,
              root_pid,
              root_epoch,
              None,
              None,
            )
          _ => self.mark_node_incomplete(out_nid)
        }
        output_specs.push((i, out_nid, None, name, is_wc, rel.span))
      }
    }
  }

  // Expand all output-reachable column and rowset states iteratively, then
  // detect malformed non-Looped cycles and ungrounded rowsets.
  self.drain_worklist()
  self.mark_graph_anomalies()

  // Extract per-output-column summaries from the shared dependency graph.
  let columns : Array[OutputColumnLineage] = []
  for spec in output_specs {
    let (index, out_nid, cid_opt, name, is_wc, col_span) = spec
    let (sources, transforms, params, is_opaque, raw_incomplete) = self.summarize_from_seeds(
      [out_nid],
      Direct,
      None,
    )
    let col_incomplete = raw_incomplete || (is_wc && sources.is_empty())
    if col_incomplete {
      query_incomplete = true
    }
    columns.push({
      index,
      node_id: out_nid,
      cid: cid_opt,
      name,
      is_wildcard: is_wc,
      sources,
      transforms,
      params,
      is_opaque,
      is_incomplete: col_incomplete,
      span: col_span,
    })
  }

  // Collect query-level predicate dependencies (`Filter`, `Join` ON, `Sort`, `Take`,
  // `Aggregate` partition keys, `Remove`/`Intersect` matching columns) without
  // polluting any `OutputColumn` subgraph.
  let pred_seed_nodes : Array[Int32] = []
  let pred_direct_params : Array[String] = []
  let seen_pred_params : Map[String, Bool] = Map([])
  let mut has_opaque_predicate = false
  let mut pred_incomplete = false
  for seed in self.predicate_seeds {
    match seed {
      SeedExpr(expr, _pid, _epoch, rowset_opt) => {
        let deps = collect_expr_deps(expr)
        for p in deps.params {
          if !seen_pred_params.contains(p) {
            seen_pred_params.set(p, true)
            pred_direct_params.push(p)
          }
        }
        if deps.has_sstring {
          has_opaque_predicate = true
        }
        for c in deps.col_refs {
          let cn = self.get_or_create_col_node(c, None)
          pred_seed_nodes.push(cn)
        }
        if deps.has_relation_level_call {
          match rowset_opt {
            Some(rs_id) =>
              pred_seed_nodes.push(self.get_or_create_rowset_node(rs_id))
            None => pred_incomplete = true
          }
        }
      }
      SeedCid(c, _pid, _epoch) => {
        let cn = self.get_or_create_col_node(c, None)
        pred_seed_nodes.push(cn)
      }
    }
  }
  self.drain_worklist()
  self.mark_graph_anomalies()
  let (pred_sources, _pred_tags, pred_graph_params, pred_opaque, pred_inc) = self.summarize_from_seeds(
    pred_seed_nodes,
    Predicate,
    Some(Predicate),
  )
  if pred_opaque {
    has_opaque_predicate = true
  }
  if pred_inc {
    pred_incomplete = true
  }
  if pred_incomplete {
    query_incomplete = true
  }
  for p in pred_graph_params {
    if !seen_pred_params.contains(p) {
      seen_pred_params.set(p, true)
      pred_direct_params.push(p)
    }
  }

  if self.budget_exceeded {
    query_incomplete = true
  }
  {
    target: self.query.def.target,
    source_tables: self.source_tables,
    columns,
    predicate_sources: pred_sources,
    predicate_params: pred_direct_params,
    has_opaque_predicate,
    is_incomplete: query_incomplete,
    nodes: self.nodes,
    edges: self.edges,
  }
}

///|
fn analyze_with_stats(query : @rq.Query) -> (QueryLineage, AnalyzeStats) {
  let analyzer = Analyzer::new(query)
  let lineage = analyzer.run()
  (lineage, analyzer.stats)
}

///|
/// Package-private entrypoint exposing whether any structural or runtime graph/summary
/// budget overflow occurred during lineage analysis (zero public `.mbti` change).
fn analyze_with_budget_status(query : @rq.Query) -> (QueryLineage, Bool) {
  let analyzer = Analyzer::new(query)
  let lineage = analyzer.run()
  (lineage, analyzer.budget_exceeded)
}

///|
/// Analyze a resolved RQ `Query` and produce its complete output column lineage
/// graph, per-column summaries, and query-level predicate dependencies.
/// Total function: handles cyclic `Loop` relations, non-pipeline roots, and
/// malformed/synthetic RQ inputs without panicking (`is_incomplete` reports gaps).
pub fn analyze(query : @rq.Query) -> QueryLineage {
  let (lin, stats) = analyze_with_stats(query)
  let _ = (
    stats.expanded_col_states,
    stats.expanded_rowset_states,
    stats.summary_visits,
  )
  lin
}
