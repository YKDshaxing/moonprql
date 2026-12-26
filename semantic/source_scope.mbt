///|
/// Private logical qualifier identity. Deliberately a distinct nominal type
/// from physical `TableId`, `TableRefId` and column `cid`: a QualifierId is
/// never stored in `FrameInput.table_ref_id`, `TableRef.id` or
/// `TableColumn.table_ref_id`, and physical references and logical qualifiers
/// are never registered into one untyped integer-keyed map.
#derive(Eq)
priv struct QualifierId {
  raw : Int32
}

///|
/// Lifecycle state of one logical qualifier binding in the current relation
/// scope. `Active` can own persistent qualified source slots; `Retired` has no
/// persistent qualified slots left, but may still own immediately visible
/// output slots until those slots leave the current frame.
priv enum QualifierState {
  Active
  Retired
}

///|
/// Explicit immediate visible ownership: output column `cid` currently visible
/// under the logical alias of `owner`. Ownership is stored in the scope, never
/// inferred from alias text or from historical names.
priv struct VisibleOwner {
  cid : Int32
  owner : QualifierId
}

///|
/// One logical qualified-source binding owned by a relation scope. Identity is
/// `id` (the private QualifierId); `alias_name` is only a lookup entry. The
/// ordered `original` list preserves duplicate names, anonymous slots and OPEN
/// wildcards; `allowed` is the ordered subset of persistent qualified slot
/// indices still accessible. One logical qualifier may cover slots whose
/// physical origins differ, so each slot carries its own origin metadata.
priv struct QualifierBinding {
  id : QualifierId
  alias_name : String?
  original : Array[SourceSlot]
  allowed : Array[Int32]
  state : QualifierState
}

///|
/// Current relation scope owned by a `PipelineState` (or join operand). It is
/// a value with copy-on-write updates: mutating a child/sibling scope never
/// changes a parent or sibling snapshot, and fully exited logical instances are
/// removed from the current qualifier list so they can never take part in name
/// lookup, uniqueness/ambiguity checks or wildcard expansion again.
priv struct RelationScope {
  qualifiers : Array[QualifierBinding]
  visible : Array[VisibleOwner]
}

///|
fn RelationScope::empty() -> RelationScope {
  { qualifiers: [], visible: [], }
}

///|
fn RelationScope::clone(self : RelationScope) -> RelationScope {
  let qs : Array[QualifierBinding] = []
  for q in self.qualifiers {
    qs.push({
      id: q.id,
      alias_name: q.alias_name,
      original: q.original.copy(),
      allowed: q.allowed.copy(),
      state: q.state,
    })
  }
  { qualifiers: qs, visible: self.visible.copy(), }
}

///|
fn RelationScope::get_qualifier(
  self : RelationScope,
  qid : QualifierId,
) -> QualifierBinding? {
  for q in self.qualifiers {
    if q.id == qid {
      return Some(q)
    }
  }
  None
}

///|
fn RelationScope::qualifiers_for_alias(
  self : RelationScope,
  alias_name : String,
) -> Array[QualifierBinding] {
  let out : Array[QualifierBinding] = []
  for q in self.qualifiers {
    match q.alias_name {
      Some(a) if a == alias_name => out.push(q)
      _ => ()
    }
  }
  out
}

///|
fn RelationScope::owner_for(self : RelationScope, cid : Int32) -> QualifierId? {
  for v in self.visible {
    if v.cid == cid {
      return Some(v.owner)
    }
  }
  None
}

///|
fn RelationScope::owner_is(
  self : RelationScope,
  cid : Int32,
  qid : QualifierId,
) -> Bool {
  match self.owner_for(cid) {
    Some(o) => o == qid
    None => false
  }
}

///|
fn Resolver::alloc_qualifier_id(self : Resolver) -> QualifierId {
  let id : QualifierId = { raw: self.next_qualifier_id, }
  self.next_qualifier_id += 1
  id
}

///|
fn visible_contains_cid(visible : Array[VisibleOwner], cid : Int32) -> Bool {
  for v in visible {
    if v.cid == cid {
      return true
    }
  }
  false
}

///|
/// Build a single-qualifier scope from ordered export slots and the frame
/// columns currently exported by that logical view. Every visible column is
/// registered as immediately owned by the new qualifier.
fn Resolver::make_scope_with_qualifier(
  self : Resolver,
  alias_name : String?,
  slots : Array[SourceSlot],
  columns : Array[FrameColumn],
) -> (RelationScope, QualifierId) {
  let qid = self.alloc_qualifier_id()
  let allowed : Array[Int32] = []
  for i in 0..<slots.length() {
    allowed.push(i)
  }
  let binding : QualifierBinding = {
    id: qid,
    alias_name,
    original: slots,
    allowed,
    state: Active,
  }
  let visible : Array[VisibleOwner] = []
  for col in columns {
    match col {
      Single(_, cid, _) =>
        if !visible_contains_cid(visible, cid) {
          visible.push({ cid, owner: qid, })
        }
      All(_, _, _, wc_cid) =>
        if !visible_contains_cid(visible, wc_cid) {
          visible.push({ cid: wc_cid, owner: qid, })
        }
    }
  }
  ({ qualifiers: [binding], visible, }, qid)
}

///|
/// Build the initial scope of a freshly instantiated physical TableRef.
/// This is the only physical → logical initialization path; it never writes
/// the QualifierId into any physical identity field.
fn Resolver::create_physical_relation_scope(
  self : Resolver,
  alias_name : String?,
  table_id : Int32,
  table_ref_id : Int32,
  columns : Array[FrameColumn],
) -> (RelationScope, QualifierId) {
  let slots : Array[SourceSlot] = []
  for col in columns {
    match col {
      Single(name, cid, _) =>
        slots.push(SourceField(name, cid, table_id, table_ref_id))
      All(_, tid, tref_id, wc_cid) =>
        slots.push(SourceWildcard(wc_cid, tid, tref_id))
    }
  }
  self.make_scope_with_qualifier(alias_name, slots, columns)
}

///|
/// Derive per-slot physical origin metadata for an arbitrary ordered output
/// column list. Named slots remember the physical table ref that produced the
/// cid when it is a single physical column; computed/constant/multi-source
/// values record no single origin instead of inventing one from the first input.
fn Resolver::source_slots_for_columns(
  self : Resolver,
  columns : Array[FrameColumn],
) -> Array[SourceSlot] {
  let slots : Array[SourceSlot] = []
  for col in columns {
    match col {
      Single(name, cid, _) => {
        let (tid, tref) : (Int32, Int32) = if cid >= 0 &&
          cid < self.columns.length() {
          match self.columns[cid].origin {
            TableColumn(t, r, _) => (t, r)
            TableWildcard(t, r) => (t, r)
            _ => (-1, -1)
          }
        } else {
          (-1, -1)
        }
        slots.push(SourceField(name, cid, tid, tref))
      }
      All(_, tid, tref_id, wc_cid) =>
        slots.push(SourceWildcard(wc_cid, tid, tref_id))
    }
  }
  slots
}

///|
/// Bind the current ordered logical output to a fresh alias (Round 5B relation
/// functions / re-aliasing). The returned scope contains only the new logical
/// view; existing column cids and their value lineage are reused unchanged and
/// no physical TableRef or CTE is created.
fn Resolver::bind_current_relation_as_alias(
  self : Resolver,
  alias_name : String,
  columns : Array[FrameColumn],
) -> (RelationScope, QualifierId) {
  let slots = self.source_slots_for_columns(columns)
  self.make_scope_with_qualifier(Some(alias_name), slots, columns)
}

///|
/// Alias of `bind_current_relation_as_alias` kept as the documented Round 5B
/// re-alias entry point.
fn Resolver::register_output_qualifier(
  self : Resolver,
  alias_name : String,
  columns : Array[FrameColumn],
) -> (RelationScope, QualifierId) {
  self.bind_current_relation_as_alias(alias_name, columns)
}

///|
fn slot_contains_cid(slot : SourceSlot, cid : Int32, wildcard : Bool) -> Bool {
  match slot {
    SourceField(_, scid, _, _) => !wildcard && scid == cid
    SourceWildcard(wc, _, _) => wildcard && wc == cid
  }
}

///|
fn slot_matches_column_origin(
  slot : SourceSlot,
  cid : Int32,
  wildcard : Bool,
  table_id : Int32,
  table_ref_id : Int32,
) -> Bool {
  match slot {
    SourceField(_, scid, tid, tref) =>
      !wildcard && scid == cid && tid == table_id && tref == table_ref_id
    SourceWildcard(wc, tid, tref) =>
      wildcard && wc == cid && tid == table_id && tref == table_ref_id
  }
}

///|
fn Resolver::column_physical_origin(
  self : Resolver,
  cid : Int32,
) -> (Int32, Int32) {
  if cid >= 0 && cid < self.columns.length() {
    match self.columns[cid].origin {
      TableColumn(tid, tref, _) => (tid, tref)
      TableWildcard(tid, tref) => (tid, tref)
      _ => (-1, -1)
    }
  } else {
    (-1, -1)
  }
}

///|
fn find_owner_in_scope(
  scope : RelationScope,
  cid : Int32,
  alias_name : String,
  wildcard : Bool,
  table_id : Int32,
  table_ref_id : Int32,
) -> QualifierId? {
  let candidates = scope.qualifiers_for_alias(alias_name)
  if candidates.length() == 1 {
    return Some(candidates[0].id)
  }
  for q in candidates {
    for slot in q.original {
      if slot_matches_column_origin(slot, cid, wildcard, table_id, table_ref_id) {
        return Some(q.id)
      }
    }
  }
  for q in candidates {
    for slot in q.original {
      if slot_contains_cid(slot, cid, wildcard) {
        return Some(q.id)
      }
    }
  }
  None
}

///|
/// Choose the current logical qualifier that owns one visible output column.
/// Existing explicit ownership is honoured first; slots created by legacy
/// stages without recorded owners are attributed only to the unique current
/// qualifier of that alias, to the qualifier whose original slot matches both
/// the cid and its physical origin, or to the qualifier whose original slots
/// contain the cid. Removed historical instances cannot match because they are
/// no longer present in the current scope.
fn Resolver::choose_visible_owner(
  self : Resolver,
  scope : RelationScope,
  col : FrameColumn,
) -> QualifierId? {
  let (cid, alias_opt, wildcard) : (Int32, String?, Bool) = match col {
    Single(_, c, a) => (c, a, false)
    All(a, _, _, wc) => (wc, a, true)
  }
  match alias_opt {
    None => None
    Some(alias_name) =>
      match scope.owner_for(cid) {
        Some(owner) =>
          match scope.get_qualifier(owner) {
            Some(q) =>
              match q.alias_name {
                Some(qa) if qa == alias_name => Some(owner)
                _ => None
              }
            None => None
          }
        None => {
          let (tid, tref) = self.column_physical_origin(cid)
          find_owner_in_scope(scope, cid, alias_name, wildcard, tid, tref)
        }
      }
  }
}

///|
/// Rebuild visible slot ownership for `frame` and drop logical instances that
/// have neither persistent allowed slots nor any immediately visible owned
/// slot (fully exited). Partial instances with at least one of the two remain,
/// so partial invalidation and complete exit stay distinct.
fn Resolver::reconcile_scope(
  self : Resolver,
  frame : Frame,
  scope : RelationScope,
) -> RelationScope {
  let new_visible : Array[VisibleOwner] = []
  for col in frame.columns {
    match self.choose_visible_owner(scope, col) {
      Some(qid) => {
        let cid = match col {
          Single(_, c, _) => c
          All(_, _, _, c) => c
        }
        if !visible_contains_cid(new_visible, cid) {
          new_visible.push({ cid, owner: qid, })
        }
      }
      None => ()
    }
  }
  let kept_q : Array[QualifierBinding] = []
  for q in scope.qualifiers {
    let mut has_visible = false
    for v in new_visible {
      if v.owner == q.id {
        has_visible = true
      }
    }
    if !q.allowed.is_empty() || has_visible {
      kept_q.push(q)
    }
  }
  let kept_visible : Array[VisibleOwner] = []
  for v in new_visible {
    let mut owner_ok = false
    for q in kept_q {
      if q.id == v.owner {
        owner_ok = true
      }
    }
    if owner_ok {
      kept_visible.push(v)
    }
  }
  { qualifiers: kept_q, visible: kept_visible, }
}

///|
/// Ordered qualified columns exposed by one current qualifier in `frame`:
/// persistent allowed slots in original export order followed by immediately
/// visible columns explicitly owned by the same qualifier. Retired instances
/// expose no persistent slots but keep their current visible ownership.
fn Resolver::effective_qualifier_columns(
  self : Resolver,
  frame : Frame,
  scope : RelationScope,
  q : QualifierBinding,
) -> Array[FrameColumn] {
  let _ = self
  let out : Array[FrameColumn] = []
  match q.alias_name {
    None => out
    Some(qual_name) => {
      for idx in q.allowed {
        if idx >= 0 && idx < q.original.length() {
          match q.original[idx] {
            SourceField(name, cid, _, _) =>
              out.push(Single(name, cid, Some(qual_name)))
            SourceWildcard(wc_cid, tid, tref_id) =>
              out.push(All(Some(qual_name), tid, tref_id, wc_cid))
          }
        }
      }
      for col in frame.columns {
        match col {
          Single(col_name, cid, Some(a)) if a == qual_name &&
            scope.owner_is(cid, q.id) => {
            let mut exists = false
            for existing in out {
              match existing {
                Single(en, ecid, _) if en == col_name && ecid == cid =>
                  exists = true
                _ => ()
              }
            }
            if !exists {
              out.push(col)
            }
          }
          All(Some(a), _, _, wc_cid) if a == qual_name &&
            scope.owner_is(wc_cid, q.id) => {
            let mut exists = false
            for existing in out {
              match existing {
                All(_, _, _, ewc) if ewc == wc_cid => exists = true
                _ => ()
              }
            }
            if !exists {
              out.push(col)
            }
          }
          _ => ()
        }
      }
      out
    }
  }
}

///|
/// Authoritative unified qualified view for `alias_name` in `frame` under
/// `scope`. Both qualified single-column lookup and `alias.*` expansion consume
/// exactly this function; current scoped bindings (persistent slots + explicit
/// visible ownership) are authoritative. Only frames with no current binding
/// for the alias (unmanaged outputs such as post-aggregate group keys) fall
/// back to direct frame alias columns.
fn Resolver::effective_qualified_columns(
  self : Resolver,
  frame : Frame,
  scope : RelationScope,
  alias_name : String,
) -> Array[FrameColumn] {
  let matching = scope.qualifiers_for_alias(alias_name)
  if matching.is_empty() {
    return frame.columns_for_alias(alias_name)
  }
  let out : Array[FrameColumn] = []
  for q in matching {
    for col in self.effective_qualifier_columns(frame, scope, q) {
      out.push(col)
    }
  }
  out
}

///|
/// Merge the left and right scopes of a JOIN into a fresh combined scope.
fn Resolver::combine_join_scopes(
  self : Resolver,
  frame : Frame,
  left : RelationScope,
  right : RelationScope,
) -> RelationScope {
  let qs : Array[QualifierBinding] = []
  for q in left.qualifiers {
    qs.push(q)
  }
  for q in right.qualifiers {
    qs.push(q)
  }
  let vis : Array[VisibleOwner] = []
  for v in left.visible {
    vis.push(v)
  }
  for v in right.visible {
    vis.push(v)
  }
  self.reconcile_scope(frame, { qualifiers: qs, visible: vis, })
}

///|
/// Resolved exclusion operation carrying actual identities, never derived from
/// a before/after frame diff or a cross-instance name set.
priv enum ExcludeAction {
  ExcludeAlias(String)
  ExcludeQualified(String, Int32)
  ExcludeUnqualified(Int32)
}

///|
/// Apply resolved negative-projection actions to an owned copy of the current
/// scope. Copy-on-write: the caller's scope snapshot is never mutated. Fully
/// excluded aliases are removed from current bindings entirely; single-slot
/// exclusions only clear the matching persistent slot and never touch other
/// slots or other instances.
fn Resolver::apply_exclude_actions(
  self : Resolver,
  scope : RelationScope,
  actions : Array[ExcludeAction],
) -> RelationScope {
  let _ = self
  let mut cur = scope.clone()
  for action in actions {
    match action {
      ExcludeAlias(alias_name) => {
        let kept_q : Array[QualifierBinding] = []
        let removed_ids : Array[QualifierId] = []
        for q in cur.qualifiers {
          match q.alias_name {
            Some(a) if a == alias_name => removed_ids.push(q.id)
            _ => kept_q.push(q)
          }
        }
        let kept_v : Array[VisibleOwner] = []
        for v in cur.visible {
          let mut drop = false
          for id in removed_ids {
            if v.owner == id {
              drop = true
            }
          }
          if !drop {
            kept_v.push(v)
          }
        }
        cur = { qualifiers: kept_q, visible: kept_v, }
      }
      ExcludeQualified(alias_name, target_cid) => {
        let next_q : Array[QualifierBinding] = []
        for q in cur.qualifiers {
          match q.alias_name {
            Some(a) if a == alias_name => {
              let kept : Array[Int32] = []
              for idx in q.allowed {
                let mut remove = false
                if idx >= 0 && idx < q.original.length() {
                  match q.original[idx] {
                    SourceField(_, cid, _, _) if cid == target_cid =>
                      remove = true
                    _ => ()
                  }
                }
                if !remove {
                  kept.push(idx)
                }
              }
              next_q.push({
                ..q,
                allowed: kept,
                state: if kept.is_empty() {
                  Retired
                } else {
                  q.state
                },
              })
            }
            _ => next_q.push(q)
          }
        }
        cur = { qualifiers: next_q, visible: cur.visible, }
      }
      ExcludeUnqualified(target_cid) => {
        let next_q : Array[QualifierBinding] = []
        for q in cur.qualifiers {
          let kept : Array[Int32] = []
          for idx in q.allowed {
            let mut remove = false
            if idx >= 0 && idx < q.original.length() {
              match q.original[idx] {
                SourceField(_, cid, _, _) if cid == target_cid => remove = true
                _ => ()
              }
            }
            if !remove {
              kept.push(idx)
            }
          }
          next_q.push({
            ..q,
            allowed: kept,
            state: if kept.is_empty() {
              Retired
            } else {
              q.state
            },
          })
        }
        cur = { qualifiers: next_q, visible: cur.visible, }
      }
    }
  }
  cur
}
