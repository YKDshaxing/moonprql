///|
/// Structured metadata for a validated external file table source (`std.read_csv`,
/// `std.read_parquet`, or `std.read_json`), cleanly distinguishing known file
/// sources (whose column schema is unknown at compile time) from opaque raw `s"..."` SQL.
#derive(Eq, Debug)
pub(all) struct FileSourceInfo {
  table_id : Int32?
  table_name : String?
  reader : String
  path : String
  credentials_redacted : Bool
  columns_known : Bool
  is_opaque : Bool
  has_explicit_options : Bool
  span : @syntax.Span
}

///|
/// Live SQL execution dependency that does not change an output column's value
/// lineage directly, such as a nested window compute reachable through a live
/// `std.rank` / `std.rank_dense` operand that executes in a preceding CTE stage.
#derive(Eq, Debug)
pub(all) struct ExecutionDependency {
  kind : String
  table_id : Int32?
  owner_cid : Int32
  owner_name : String?
  operator : String
  dependency_cids : Array[Int32]
  sources : Array[SourceRef]
  params : Array[String]
  has_opaque_sstring : Bool
  span : @syntax.Span
}

///|
/// Additive detailed lineage view preserving `QueryLineage` unchanged while
/// surfacing validated external file sources (with default URI credential
/// redaction) and live SQL execution dependencies (`rank`/`rank_dense` nested
/// window computes).
#derive(Eq, Debug)
pub(all) struct DetailedLineage {
  lineage : QueryLineage
  file_sources : Array[FileSourceInfo]
  execution_dependencies : Array[ExecutionDependency]
  has_opaque_execution_dependency : Bool
}

///|
fn lineage_to_ascii_lower(s : String) -> String {
  let sb = StringBuilder()
  for ch in s {
    let c = ch.to_int()
    if c >= 65 && c <= 90 {
      sb.write_char((c + 32).unsafe_to_char())
    } else {
      sb.write_char(ch)
    }
  }
  sb.to_string()
}

///|
fn lineage_rank_validation_arg(comp : @rq.Compute) -> (String, @rq.Expr)? {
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
fn lineage_collect_expr_cids_iter(
  root : @rq.Expr,
  refs : Array[Int32],
  seen : Map[Int32, Bool],
) -> Unit {
  let stack : Array[@rq.Expr] = [root]
  while !stack.is_empty() {
    match stack.pop() {
      None => break
      Some(expr) =>
        match expr.kind {
          ColumnRef(cid) =>
            if !seen.contains(cid) {
              seen.set(cid, true)
              refs.push(cid)
            }
          Literal(_) | Param(_) => ()
          Unary(_, inner) | Cast(inner, _) => stack.push(inner)
          Binary(_, lhs, rhs) => {
            stack.push(rhs)
            stack.push(lhs)
          }
          BuiltinCall(_, args) | Array(args) => {
            let mut idx = args.length() - 1
            while idx >= 0 {
              stack.push(args[idx])
              idx -= 1
            }
          }
          Case(branches, default_opt) => {
            if default_opt is Some(d) {
              stack.push(d)
            }
            let mut idx = branches.length() - 1
            while idx >= 0 {
              let (cond, val) = branches[idx]
              stack.push(val)
              stack.push(cond)
              idx -= 1
            }
          }
          SString(parts) | FString(parts) => {
            let mut idx = parts.length() - 1
            while idx >= 0 {
              if parts[idx] is Expr(e, _) {
                stack.push(e)
              }
              idx -= 1
            }
          }
          Range(start_opt, end_opt) => {
            if end_opt is Some(e) {
              stack.push(e)
            }
            if start_opt is Some(s) {
              stack.push(s)
            }
          }
        }
    }
  }
}

///|
fn lineage_collect_compute_cids(
  comp : @rq.Compute,
  refs : Array[Int32],
  seen : Map[Int32, Bool],
) -> Unit {
  if lineage_rank_validation_arg(comp) is None {
    lineage_collect_expr_cids_iter(comp.expr, refs, seen)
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
      if frame.start is Some(s) {
        lineage_collect_expr_cids_iter(s, refs, seen)
      }
      if frame.end is Some(e) {
        lineage_collect_expr_cids_iter(e, refs, seen)
      }
    }
  }
}

///|
fn lineage_take_is_noop(take : @rq.Take) -> Bool {
  match (take.range_start, take.range_end) {
    (Some(start_expr), None) => @rq.eval_const_int64(start_expr) == Some(1L)
    _ => false
  }
}

///|
fn lineage_decl_has_wildcard_and_singles(decl : @rq.TableDecl) -> Bool {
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
fn lineage_downstream_selects_tref_wildcard(
  query : @rq.Query,
  transforms : Array[@rq.Transform],
  from_idx : Int32,
  tref : @rq.TableRef,
) -> Bool {
  let wc_cids : Map[Int32, Bool] = Map([])
  for pair in tref.columns {
    if pair.0 == Wildcard {
      wc_cids.set(pair.1, true)
    }
  }
  for i in from_idx..<transforms.length() {
    match transforms[i] {
      Select(cids) => {
        for cid in cids {
          if wc_cids.contains(cid) {
            return true
          }
          if query.column_meta(cid) is Some(meta) &&
            meta.origin is TableWildcard(_, tid) &&
            tid == tref.id {
            return true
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
          if query.column_meta(l_cid) is Some(meta) &&
            meta.origin is TableWildcard(_, tid) &&
            tid == tref.id {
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
fn lineage_decl_inner_shadows_extra(
  query : @rq.Query,
  decl : @rq.TableDecl,
  extra_single_names : Map[String, Bool],
  shadows_memo : Map[Int32, Bool],
) -> Bool {
  match shadows_memo.get(decl.id) {
    Some(v) => return v
    None => ()
  }
  let cid_shadows_extra = fn(rcid : Int32) -> Bool {
    match query.column_meta(rcid) {
      Some(meta) =>
        match meta.origin {
          TableColumn(_, _, cname) =>
            extra_single_names.contains(lineage_to_ascii_lower(cname))
          LoopCol(_, _) | SetOp(_, _, _) =>
            match meta.name {
              Some(cname) if !cname.is_empty() =>
                extra_single_names.contains(lineage_to_ascii_lower(cname))
              _ => false
            }
          _ => false
        }
      None => false
    }
  }
  let mut found = false
  if decl.relation.kind is Pipeline(inner_trs) {
    for tr in inner_trs {
      let refs : Array[Int32] = []
      let seen : Map[Int32, Bool] = Map([])
      match tr {
        Compute(comp) => lineage_collect_compute_cids(comp, refs, seen)
        Filter(pred) | Join(_, _, pred, _) =>
          lineage_collect_expr_cids_iter(pred, refs, seen)
        Sort(sorts) =>
          for cs in sorts {
            refs.push(cs.column)
          }
        Take(take) => {
          for pcid in take.partition {
            refs.push(pcid)
          }
          for cs in take.sort {
            refs.push(cs.column)
          }
        }
        Aggregate(part_cids, agg_cids) => {
          for rcid in part_cids {
            refs.push(rcid)
          }
          for rcid in agg_cids {
            refs.push(rcid)
          }
        }
        _ => ()
      }
      for rcid in refs {
        if cid_shadows_extra(rcid) {
          found = true
          break
        }
      }
      if found {
        break
      }
    }
  }
  shadows_memo.set(decl.id, found)
  found
}

///|
fn lineage_open_consumer_must_inline_decl(
  query : @rq.Query,
  decl : @rq.TableDecl,
  tref : @rq.TableRef,
  transforms : Array[@rq.Transform],
  shadows_memo : Map[Int32, Bool],
) -> Bool {
  if !lineage_decl_has_wildcard_and_singles(decl) {
    return false
  }
  let extra_single_cids : Map[Int32, Bool] = Map([])
  let extra_single_names : Map[String, Bool] = Map([])
  let decl_col_count = decl.relation.columns.length()
  for i in 0..<decl_col_count {
    match decl.relation.columns[i] {
      Single(None) => return true
      Single(Some(name)) => {
        extra_single_names.set(lineage_to_ascii_lower(name), true)
        if i < tref.columns.length() {
          extra_single_cids.set(tref.columns[i].1, true)
        }
      }
      Wildcard => ()
    }
  }
  let mut wc_offset : Int32 = -1
  let mut wc_count : Int32 = 0
  let decl_cids : Array[Int32] = []
  if tref.columns.length() < decl_col_count {
    return true
  }
  for j in 0..<decl_col_count {
    let (rel_col, cid) = tref.columns[j]
    decl_cids.push(cid)
    if rel_col == Wildcard {
      wc_offset = j
      wc_count += 1
    }
  }
  if wc_count != 1 || wc_offset < 0 {
    return true
  }
  let tref_wc_cid = decl_cids[wc_offset]
  let last_tr_idx = transforms.length() - 1
  for ti in 1..<transforms.length() {
    if transforms[ti] is Select(scids) {
      let scid_pos : Map[Int32, Int32] = Map([])
      let scid_count : Map[Int32, Int32] = Map([])
      for idx in 0..<scids.length() {
        let scid = scids[idx]
        if !scid_pos.contains(scid) {
          scid_pos.set(scid, idx)
        }
        scid_count.set(scid, scid_count.get(scid).unwrap_or(0) + 1)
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
  }
  if lineage_decl_inner_shadows_extra(
      query, decl, extra_single_names, shadows_memo,
    ) {
    return true
  }
  for i in 1..<transforms.length() {
    let refs : Array[Int32] = []
    let seen : Map[Int32, Bool] = Map([])
    match transforms[i] {
      Filter(pred) | Join(_, _, pred, _) =>
        lineage_collect_expr_cids_iter(pred, refs, seen)
      Compute(comp) => lineage_collect_compute_cids(comp, refs, seen)
      Sort(sorts) =>
        for cs in sorts {
          refs.push(cs.column)
        }
      Take(take) => {
        for pcid in take.partition {
          refs.push(pcid)
        }
        for cs in take.sort {
          refs.push(cs.column)
        }
      }
      Aggregate(part_cids, agg_cids) => {
        for cid in part_cids {
          refs.push(cid)
        }
        for cid in agg_cids {
          refs.push(cid)
        }
      }
      SetOp(_, _, mapping, _) =>
        for triple in mapping {
          refs.push(triple.1)
        }
      _ => ()
    }
    for cid in refs {
      if extra_single_cids.contains(cid) {
        return true
      }
    }
  }
  false
}

///|
fn lineage_decl_has_window_budgeted(
  query : @rq.Query,
  decl : @rq.TableDecl,
  has_win_memo : Map[Int32, Bool],
  steps_ref : Array[Int32],
) -> (Bool, Bool) {
  match has_win_memo.get(decl.id) {
    Some(v) => return (v, true)
    None => ()
  }
  let visited : Map[Int32, Bool] = Map([])
  let visited_ids : Array[Int32] = []
  let parent : Map[Int32, Int32] = Map([])
  let mark_ancestors_true = fn(start_id : Int32) -> Unit {
    let mut p = start_id
    while true {
      has_win_memo.set(p, true)
      match parent.get(p) {
        Some(prev) if prev != p => p = prev
        _ => break
      }
    }
  }
  let stack : Array[@rq.TableDecl] = [decl]
  while !stack.is_empty() {
    match stack.pop() {
      None => break
      Some(cur) => {
        if visited.contains(cur.id) {
          continue
        }
        if !lineage_charge_steps(steps_ref, 1) {
          return (false, false)
        }
        match has_win_memo.get(cur.id) {
          Some(true) => {
            mark_ancestors_true(cur.id)
            return (true, true)
          }
          Some(false) => {
            visited.set(cur.id, true)
            continue
          }
          None => ()
        }
        visited.set(cur.id, true)
        visited_ids.push(cur.id)
        if cur.relation.kind is Pipeline(trs) {
          for tr in trs {
            match tr {
              From(tref) | Join(_, tref, _, _) | SetOp(_, tref, _, _) =>
                if !visited.contains(tref.source) &&
                  query.table_decl(tref.source) is Some(up) {
                  if up.id != decl.id && !parent.contains(up.id) {
                    parent.set(up.id, cur.id)
                  }
                  stack.push(up)
                }
              Compute(comp) if comp.window is Some(_) => {
                mark_ancestors_true(cur.id)
                return (true, true)
              }
              Take(take) if !take.partition.is_empty() => {
                mark_ancestors_true(cur.id)
                return (true, true)
              }
              _ => ()
            }
          }
        }
      }
    }
  }
  for vid in visited_ids {
    has_win_memo.set(vid, false)
  }
  (false, true)
}

///|
fn lineage_decl_has_trailing_sort_budgeted(
  query : @rq.Query,
  decl : @rq.TableDecl,
  has_sort_memo : Map[Int32, Bool],
  steps_ref : Array[Int32],
) -> (Bool, Bool) {
  match has_sort_memo.get(decl.id) {
    Some(v) => return (v, true)
    None => ()
  }
  let visited : Map[Int32, Bool] = Map([])
  let chain : Array[Int32] = []
  let mut cur_opt : @rq.TableDecl? = Some(decl)
  let mut found = false
  while cur_opt is Some(cur) {
    match has_sort_memo.get(cur.id) {
      Some(v) => {
        found = v
        break
      }
      None => ()
    }
    if visited.contains(cur.id) {
      found = false
      break
    }
    if !lineage_charge_steps(steps_ref, 1) {
      return (false, false)
    }
    visited.set(cur.id, true)
    chain.push(cur.id)
    match cur.relation.kind {
      Pipeline(trs) if trs.length() >= 2 => {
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
                stage_has_take = false
              } else {
                if !take.sort.is_empty() {
                  has_active_sort = true
                }
                if !lineage_take_is_noop(take) {
                  stage_has_take = true
                }
              }
            Aggregate(_, _) | SetOp(_, _, _, _) => {
              has_active_sort = false
              stage_has_take = false
              saw_aggregate = true
            }
            Join(_, _, _, _) | Filter(_) | Compute(_) | Select(_) =>
              if stage_has_take {
                stage_has_take = false
              }
            _ => ()
          }
        }
        if has_active_sort && !stage_has_take {
          found = true
          break
        }
        if !has_active_sort && !stage_has_take && !saw_aggregate {
          if trs[0] is From(inner_tref) {
            cur_opt = query.table_decl(inner_tref.source)
            continue
          }
        }
        found = false
        break
      }
      _ => {
        found = false
        break
      }
    }
  }
  for cid in chain {
    has_sort_memo.set(cid, found)
  }
  (found, true)
}

///|
fn lineage_should_inline_from_table_decl_budgeted(
  query : @rq.Query,
  decl : @rq.TableDecl,
  tref : @rq.TableRef,
  transforms : Array[@rq.Transform],
  has_win_memo : Map[Int32, Bool],
  has_sort_memo : Map[Int32, Bool],
  shadows_memo : Map[Int32, Bool],
  steps_ref : Array[Int32],
) -> (Bool, Bool) {
  let consumer_is_open = lineage_downstream_selects_tref_wildcard(
    query, transforms, 1, tref,
  )
  let (must_inline_for_sort, ok_sort) = lineage_decl_has_trailing_sort_budgeted(
    query, decl, has_sort_memo, steps_ref,
  )
  if !ok_sort {
    return (false, false)
  }
  if must_inline_for_sort {
    return (true, true)
  }
  if !lineage_decl_has_wildcard_and_singles(decl) {
    return (false, true)
  }
  if !consumer_is_open {
    return (true, true)
  }
  let (has_win, ok_win) = lineage_decl_has_window_budgeted(
    query, decl, has_win_memo, steps_ref,
  )
  if !ok_win {
    return (false, false)
  }
  if has_win {
    return (true, true)
  }
  (
    lineage_open_consumer_must_inline_decl(
      query, decl, tref, transforms, shadows_memo,
    ),
    true,
  )
}

///|
fn lineage_remap_cid(cid : Int32, remap : Map[Int32, Int32]) -> Int32 {
  match remap.get(cid) {
    Some(m) => m
    None => cid
  }
}

///|
fn lineage_remap_expr(expr : @rq.Expr, remap : Map[Int32, Int32]) -> @rq.Expr {
  let kind : @rq.ExprKind = match expr.kind {
    ColumnRef(cid) => ColumnRef(lineage_remap_cid(cid, remap))
    Literal(_) | Param(_) => expr.kind
    Unary(op, inner) => Unary(op, lineage_remap_expr(inner, remap))
    Binary(op, lhs, rhs) =>
      Binary(op, lineage_remap_expr(lhs, remap), lineage_remap_expr(rhs, remap))
    BuiltinCall(name, args) =>
      BuiltinCall(name, [ for a in args => lineage_remap_expr(a, remap) ])
    Cast(inner, ty) => Cast(lineage_remap_expr(inner, remap), ty)
    Case(branches, otherwise) =>
      Case(
        [
          for pair in branches => {
            (
              lineage_remap_expr(pair.0, remap),
              lineage_remap_expr(pair.1, remap),
            )
          }
        ],
        match otherwise {
          Some(o) => Some(lineage_remap_expr(o, remap))
          None => None
        },
      )
    SString(parts) =>
      SString(
        [
          for part in parts => {
            match part {
              Literal(s) => Literal(s)
              Expr(e, fmt) => Expr(lineage_remap_expr(e, remap), fmt)
            }
          }
        ],
      )
    FString(parts) =>
      FString(
        [
          for part in parts => {
            match part {
              Literal(s) => Literal(s)
              Expr(e, fmt) => Expr(lineage_remap_expr(e, remap), fmt)
            }
          }
        ],
      )
    Array(items) => Array([ for it in items => lineage_remap_expr(it, remap) ])
    Range(s_opt, e_opt) =>
      Range(
        match s_opt {
          Some(s) => Some(lineage_remap_expr(s, remap))
          None => None
        },
        match e_opt {
          Some(e) => Some(lineage_remap_expr(e, remap))
          None => None
        },
      )
  }
  { kind, span: expr.span, }
}

///|
fn lineage_remap_sorts(
  sorts : Array[@rq.ColumnSort],
  remap : Map[Int32, Int32],
) -> Array[@rq.ColumnSort] {
  [
    for s in sorts => {
      { direction: s.direction, column: lineage_remap_cid(s.column, remap), }
    }
  ]
}

///|
fn lineage_remap_window(
  win : @rq.Window,
  remap : Map[Int32, Int32],
) -> @rq.Window {
  {
    frame: match win.frame {
      Some(fr) =>
        Some({
          kind: fr.kind,
          start: match fr.start {
            Some(s) => Some(lineage_remap_expr(s, remap))
            None => None
          },
          end: match fr.end {
            Some(e) => Some(lineage_remap_expr(e, remap))
            None => None
          },
        })
      None => None
    },
    partition: [
      for p in win.partition => lineage_remap_cid(p, remap)
    ],
    sort: lineage_remap_sorts(win.sort, remap),
  }
}

///|
fn lineage_remap_transform(
  tr : @rq.Transform,
  remap : Map[Int32, Int32],
) -> @rq.Transform {
  match tr {
    Compute(comp) =>
      Compute({
        id: comp.id,
        expr: lineage_remap_expr(comp.expr, remap),
        window: match comp.window {
          Some(w) => Some(lineage_remap_window(w, remap))
          None => None
        },
        is_aggregation: comp.is_aggregation,
        name: comp.name,
        span: comp.span,
      })
    Filter(pred) => Filter(lineage_remap_expr(pred, remap))
    Sort(sorts) => Sort(lineage_remap_sorts(sorts, remap))
    Take(take) =>
      Take({
        range_start: match take.range_start {
          Some(e) => Some(lineage_remap_expr(e, remap))
          None => None
        },
        range_end: match take.range_end {
          Some(e) => Some(lineage_remap_expr(e, remap))
          None => None
        },
        partition: [
          for p in take.partition => lineage_remap_cid(p, remap)
        ],
        sort: lineage_remap_sorts(take.sort, remap),
      })
    Select(cids) => Select([ for cid in cids => lineage_remap_cid(cid, remap) ])
    Join(side, right_tref, cond, jspan) =>
      Join(side, right_tref, lineage_remap_expr(cond, remap), jspan)
    Aggregate(part_cids, agg_cids) =>
      Aggregate(
        [
          for cid in part_cids => lineage_remap_cid(cid, remap)
        ],
        [
          for cid in agg_cids => lineage_remap_cid(cid, remap)
        ],
      )
    SetOp(kind, bottom_tref, mapping, sspan) =>
      SetOp(
        kind,
        bottom_tref,
        [
          for t in mapping => (t.0, lineage_remap_cid(t.1, remap), t.2)
        ],
        sspan,
      )
    other => other
  }
}

///|
fn lineage_inline_pipeline_from_decls(
  query : @rq.Query,
  raw_transforms : Array[@rq.Transform],
  owner_tid : Int32?,
  has_win_memo : Map[Int32, Bool],
  has_sort_memo : Map[Int32, Bool],
  shadows_memo : Map[Int32, Bool],
  steps_ref : Array[Int32],
) -> (Array[@rq.Transform], Bool) {
  let mut transforms = raw_transforms
  let inlined_decls : Array[Int32] = []
  if owner_tid is Some(tid) {
    inlined_decls.push(tid)
  }
  let mut steps : Int32 = 0
  while steps < 256 && !transforms.is_empty() {
    guard transforms[0] is From(tref) else { break }
    let decl = match query.table_decl(tref.source) {
      Some(d) => d
      None => break
    }
    if inlined_decls.contains(decl.id) {
      break
    }
    let (should_inline, ok_check) = lineage_should_inline_from_table_decl_budgeted(
      query, decl, tref, transforms, has_win_memo, has_sort_memo, shadows_memo, steps_ref,
    )
    if !ok_check {
      return ([], false)
    }
    if !should_inline {
      break
    }
    guard decl.relation.kind is Pipeline(inner_trs) else { break }
    if inner_trs.length() < 2 {
      break
    }
    guard inner_trs[inner_trs.length() - 1] is Select(inner_sel_cids) else {
      break
    }
    if inner_sel_cids.length() != decl.relation.columns.length() ||
      tref.columns.length() < decl.relation.columns.length() {
      break
    }
    if !lineage_charge_steps(
        steps_ref,
        inner_trs.length() + transforms.length(),
      ) {
      return ([], false)
    }
    inlined_decls.push(decl.id)
    steps += 1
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
      merged.push(lineage_remap_transform(transforms[i], remap))
    }
    transforms = merged
  }
  if steps > 0 && !lineage_transforms_within_budget(transforms, [0]) {
    return ([], false)
  }
  (transforms, true)
}

///|
/// Package-private exact 1-to-1 mirror of `@rq.inspect_rank_execution_deps`'s
/// `From(TableDecl)` pipeline inlining phase (`500_000` step budget, `steps < 256`,
/// shared `has_win_memo`/`has_sort_memo`/`shadows_memo`, exact open-consumer decision,
/// exact CID remapping, and exact BFS order) so `analyze_detailed_with_options` detects
/// inlining-budget exhaustion with zero `.mbti` diff and zero decision divergence.
fn lineage_inlining_within_budget(query : @rq.Query) -> Bool {
  let steps_ref : Array[Int32] = [0]
  let visited_tids : Map[Int32, Bool] = Map([])
  let pending_tids : Array[Int32] = []
  let has_win_memo : Map[Int32, Bool] = Map([])
  let has_sort_memo : Map[Int32, Bool] = Map([])
  let shadows_memo : Map[Int32, Bool] = Map([])
  let enqueue_tref = fn(tref : @rq.TableRef) -> Unit {
    if !visited_tids.contains(tref.source) {
      visited_tids.set(tref.source, true)
      pending_tids.push(tref.source)
    }
  }
  let check_rel = fn(tid_opt : Int32?, rel : @rq.Relation) -> Bool {
    match rel.kind {
      Pipeline(raw_trs) => {
        let (inlined, ok) = lineage_inline_pipeline_from_decls(
          query, raw_trs, tid_opt, has_win_memo, has_sort_memo, shadows_memo, steps_ref,
        )
        if !ok {
          return false
        }
        for tr in inlined {
          match tr {
            From(tref) | Join(_, tref, _, _) | SetOp(_, tref, _, _) =>
              enqueue_tref(tref)
            _ => ()
          }
        }
        true
      }
      Loop(init_ref, _, raw_step) => {
        enqueue_tref(init_ref)
        let (inlined_step, ok) = lineage_inline_pipeline_from_decls(
          query, raw_step, tid_opt, has_win_memo, has_sort_memo, shadows_memo, steps_ref,
        )
        if !ok {
          return false
        }
        for tr in inlined_step {
          match tr {
            From(tref) | Join(_, tref, _, _) | SetOp(_, tref, _, _) =>
              enqueue_tref(tref)
            _ => ()
          }
        }
        true
      }
      _ => true
    }
  }
  if !check_rel(None, query.relation) {
    return false
  }
  let mut p_idx = 0
  while p_idx < pending_tids.length() {
    let tid = pending_tids[p_idx]
    p_idx += 1
    if query.table_decl(tid) is Some(tbl) {
      if !check_rel(Some(tbl.id), tbl.relation) {
        return false
      }
    }
  }
  true
}

///|
/// Package-private execution dependency inspection returning `(deps, budget_exceeded)`.
fn inspect_execution_dependencies_checked(
  query : @rq.Query,
) -> (Array[ExecutionDependency], Bool) {
  if !lineage_query_within_budget(query) ||
    !lineage_inlining_within_budget(query) {
    return ([], true)
  }
  let rq_deps = @rq.inspect_rank_execution_deps(query)
  if rq_deps.is_empty() {
    return ([], false)
  }
  let analyzer = Analyzer::new(query)
  let _ = analyzer.build_index()
  if analyzer.budget_exceeded {
    return ([], true)
  }
  let out : Array[ExecutionDependency] = []
  for dep in rq_deps {
    let seed_nodes : Array[Int32] = []
    for dcid in dep.dependency_cids {
      seed_nodes.push(analyzer.get_or_create_col_node(dcid, None))
    }
    analyzer.drain_worklist()
    if analyzer.budget_exceeded {
      return ([], true)
    }
    analyzer.mark_graph_anomalies()
    let (sources, _tags, graph_params, graph_opaque, _inc) = analyzer.summarize_from_seeds(
      seed_nodes,
      Direct,
      None,
    )
    if analyzer.budget_exceeded {
      return ([], true)
    }
    let all_params : Array[String] = []
    let seen_p : Map[String, Bool] = Map([])
    for p in dep.params {
      if !seen_p.contains(p) {
        seen_p.set(p, true)
        all_params.push(p)
      }
    }
    for p in graph_params {
      if !seen_p.contains(p) {
        seen_p.set(p, true)
        all_params.push(p)
      }
    }
    all_params.sort()
    out.push({
      kind: "rank_nested_window",
      table_id: dep.table_id,
      owner_cid: dep.rank_cid,
      owner_name: dep.rank_name,
      operator: dep.rank_fn,
      dependency_cids: dep.dependency_cids,
      sources,
      params: all_params,
      has_opaque_sstring: dep.has_opaque_sstring || graph_opaque,
      span: dep.span,
    })
  }
  (out, false)
}

///|
/// Inspect live SQL execution dependencies (currently `std.rank` / `std.rank_dense`
/// nested window computes) for a resolved RQ `Query`, resolving each dependency's
/// upstream `SourceRef`s, `$params`, and `s"..."` opacity using the lineage graph.
pub fn inspect_execution_dependencies(
  query : @rq.Query,
) -> Array[ExecutionDependency] {
  let (deps, _) = inspect_execution_dependencies_checked(query)
  deps
}

///|
/// Analyze a resolved RQ `Query` and produce a `DetailedLineage` preserving
/// `analyze(query)` verbatim while adding validated file sources (with optional
/// URI credential redaction, enabled by default) and live execution dependencies.
/// If any structural, graph-traversal, summary, or inlining budget is exceeded,
/// `lineage.is_incomplete` is guaranteed `true` and both dependency arrays are cleared.
pub fn analyze_detailed_with_options(
  query : @rq.Query,
  redact_credentials~ : Bool = true,
) -> DetailedLineage {
  if !lineage_query_within_budget(query) {
    return {
      lineage: empty_incomplete_lineage(query),
      file_sources: [],
      execution_dependencies: [],
      has_opaque_execution_dependency: false,
    }
  }
  let (base_lineage, base_budget_exceeded) = analyze_with_budget_status(query)
  if base_budget_exceeded {
    return {
      lineage: { ..base_lineage, is_incomplete: true, },
      file_sources: [],
      execution_dependencies: [],
      has_opaque_execution_dependency: false,
    }
  }
  let (execution_dependencies, dep_budget_exceeded) = inspect_execution_dependencies_checked(
    query,
  )
  if dep_budget_exceeded {
    return {
      lineage: { ..base_lineage, is_incomplete: true, },
      file_sources: [],
      execution_dependencies: [],
      has_opaque_execution_dependency: false,
    }
  }
  let file_sources : Array[FileSourceInfo] = []
  for item in @rq.inspect_file_sources(query) {
    let (tid_opt, name_opt, spec) = item
    let (path, credentials_redacted) = if redact_credentials {
      @rq.redact_uri_credentials(spec.path)
    } else {
      (spec.path, false)
    }
    file_sources.push({
      table_id: tid_opt,
      table_name: name_opt,
      reader: spec.reader,
      path,
      credentials_redacted,
      columns_known: false,
      is_opaque: false,
      has_explicit_options: spec.has_explicit_opts,
      span: spec.span,
    })
  }
  let mut has_opaque_execution_dependency = false
  for dep in execution_dependencies {
    if dep.has_opaque_sstring {
      has_opaque_execution_dependency = true
      break
    }
  }
  {
    lineage: base_lineage,
    file_sources,
    execution_dependencies,
    has_opaque_execution_dependency,
  }
}

///|
/// Analyze a resolved RQ `Query` into `DetailedLineage` with default URI
/// credential redaction enabled.
pub fn analyze_detailed(query : @rq.Query) -> DetailedLineage {
  analyze_detailed_with_options(query, redact_credentials=true)
}

///|
fn write_file_source_info_json(
  sb : StringBuilder,
  info : FileSourceInfo,
) -> Unit {
  sb.write_string("{\"table_id\":")
  write_opt_int_json(sb, info.table_id)
  sb.write_string(",\"table_name\":")
  write_opt_string_json(sb, info.table_name)
  sb.write_string(",\"reader\":")
  write_json_string(sb, info.reader)
  sb.write_string(",\"path\":")
  write_json_string(sb, info.path)
  sb.write_string(",\"credentials_redacted\":")
  write_bool_json(sb, info.credentials_redacted)
  sb.write_string(",\"columns_known\":")
  write_bool_json(sb, info.columns_known)
  sb.write_string(",\"is_opaque\":")
  write_bool_json(sb, info.is_opaque)
  sb.write_string(",\"has_explicit_options\":")
  write_bool_json(sb, info.has_explicit_options)
  sb.write_string(",\"span\":")
  write_span_json(sb, info.span)
  sb.write_char('}')
}

///|
fn write_execution_dependency_json(
  sb : StringBuilder,
  dep : ExecutionDependency,
) -> Unit {
  sb.write_string("{\"kind\":")
  write_json_string(sb, dep.kind)
  sb.write_string(",\"table_id\":")
  write_opt_int_json(sb, dep.table_id)
  sb.write_string(",\"owner_cid\":")
  sb.write_string(dep.owner_cid.to_string())
  sb.write_string(",\"owner_name\":")
  write_opt_string_json(sb, dep.owner_name)
  sb.write_string(",\"operator\":")
  write_json_string(sb, dep.operator)
  sb.write_string(",\"dependency_cids\":[")
  for i in 0..<dep.dependency_cids.length() {
    if i > 0 {
      sb.write_char(',')
    }
    sb.write_string(dep.dependency_cids[i].to_string())
  }
  sb.write_string("],\"sources\":")
  write_source_refs_json(sb, dep.sources)
  sb.write_string(",\"params\":")
  write_string_array_json(sb, dep.params)
  sb.write_string(",\"has_opaque_sstring\":")
  write_bool_json(sb, dep.has_opaque_sstring)
  sb.write_string(",\"span\":")
  write_span_json(sb, dep.span)
  sb.write_char('}')
}

///|
/// Serialize a `FileSourceInfo` record into deterministic JSON.
pub fn FileSourceInfo::to_json(self : FileSourceInfo) -> String {
  let sb = StringBuilder()
  write_file_source_info_json(sb, self)
  sb.to_string()
}

///|
/// Serialize an `ExecutionDependency` record into deterministic JSON.
pub fn ExecutionDependency::to_json(self : ExecutionDependency) -> String {
  let sb = StringBuilder()
  write_execution_dependency_json(sb, self)
  sb.to_string()
}

///|
/// Serialize a `DetailedLineage` record into deterministic JSON.
pub fn DetailedLineage::to_json(self : DetailedLineage) -> String {
  let sb = StringBuilder()
  sb.write_string("{\"kind\":\"detailed_lineage\",\"lineage\":")
  sb.write_string(self.lineage.to_json())
  sb.write_string(",\"file_sources\":[")
  for i in 0..<self.file_sources.length() {
    if i > 0 {
      sb.write_char(',')
    }
    write_file_source_info_json(sb, self.file_sources[i])
  }
  sb.write_string("],\"execution_dependencies\":[")
  for i in 0..<self.execution_dependencies.length() {
    if i > 0 {
      sb.write_char(',')
    }
    write_execution_dependency_json(sb, self.execution_dependencies[i])
  }
  sb.write_string("],\"has_opaque_execution_dependency\":")
  write_bool_json(sb, self.has_opaque_execution_dependency)
  sb.write_char('}')
  sb.to_string()
}
