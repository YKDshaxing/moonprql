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
