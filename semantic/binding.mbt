///|
/// How a field acquired its visible name binding. Value identity stays in the
/// RQ `ColumnOrigin`/`cid`; this only records why a name is bound to that cid.
priv enum BindingProvenance {
  /// Read directly from a known physical table/schema column or a materialized
  /// physical source column.
  PhysicalSource
  /// Explicitly created by the user in this relation (`derive`/`select` alias
  /// or aggregate output) and allowed to shadow wildcard origins visible at
  /// creation time.
  UserBinding
  /// Re-exported from another relation's rel_export contract through `TableRef`
  /// re-instantiation.
  ExportedBinding
  /// An unknown-schema wildcard source itself (not a named field).
  WildcardSource
}

///|
/// Field-level binding provenance and certainty.
///
/// `schema_backed` is the structured field-certainty fact consumed by existing
/// name-resolution rules; `catalog_backed` is the narrower external catalog
/// evidence that can travel across relation boundaries (LET, re-instantiation,
/// SETOP, LOOP) independently of the current RQ `ColumnOrigin` node kind.
/// Invariant: legal constructions maintain `catalog_backed => schema_backed`.
/// Inline `Literal` columns carry `schema_backed=true, catalog_backed=false`.
///
/// `resolved_origins` lists the wildcard origin identities a field binding is
/// proven to shadow/resolve. A wildcard origin present in the frame that is
/// not listed keeps the name ambiguous (under schema-aware evidence). The
/// list is immutable once created; pass-through stages reuse the same binding
/// instead of widening it, and relation rel_export/re-instantiation remaps origin
/// identities to fresh ones.
priv struct FieldBinding {
  provenance : BindingProvenance
  schema_backed : Bool
  catalog_backed : Bool
  resolved_origins : Array[Int32]
}

///|
/// One slot of a relation rel_export contract aligned 1-to-1 with
/// `@rq.Relation.columns`.
priv enum ExportSlot {
  /// Named explicit output slot: `(resolved_wildcard_groups, schema_backed,
  /// catalog_backed, provenance)`.
  ExportSingle(Array[Int32], Bool, Bool, BindingProvenance)
  /// Unknown wildcard slot referring to a wildcard group index.
  ExportWildcard(Int32)
}

///|
/// Immutable rel_export contract captured from a resolved relation pipeline.
/// Wildcard groups allow duplicate or shared wildcard slots to remain one
/// logical origin within a single relation instance while two separate
/// `TableRef` instances always receive fresh origin identities.
priv struct RelationExport {
  slots : Array[ExportSlot]
  wildcard_group_count : Int32
}

///|
fn field_binding_new(
  provenance : BindingProvenance,
  schema_backed : Bool,
  catalog_backed : Bool,
  resolved_origins : Array[Int32],
) -> FieldBinding {
  { provenance, schema_backed, catalog_backed, resolved_origins, }
}

///|
fn Resolver::alloc_origin_id(self : Resolver) -> Int32 {
  let id = self.next_origin_id
  self.next_origin_id += 1
  id
}

///|
/// Register a brand-new unknown-wildcard origin instance for `wc_cid`.
fn Resolver::register_wildcard_origin(self : Resolver, wc_cid : Int32) -> Int32 {
  let origin = self.alloc_origin_id()
  self.wildcard_binding_origins.set(wc_cid, origin)
  origin
}

///|
/// Return the stable origin identity for a wildcard column cid, allocating a
/// fallback identity only for legacy paths that predate binding registration.
fn Resolver::origin_for_wildcard(self : Resolver, wc_cid : Int32) -> Int32 {
  match self.wildcard_binding_origins.get(wc_cid) {
    Some(origin) => origin
    None => self.register_wildcard_origin(wc_cid)
  }
}

///|
/// Distinct wildcard origin identities present in `columns` (order-preserving).
fn Resolver::origins_in_columns(
  self : Resolver,
  columns : Array[FrameColumn],
) -> Array[Int32] {
  let out : Array[Int32] = []
  for col in columns {
    match col {
      All(_, _, _, wc_cid) => {
        let origin = self.origin_for_wildcard(wc_cid)
        if !out.contains(origin) {
          out.push(origin)
        }
      }
      Single(_, _, _) => ()
    }
  }
  out
}

///|
/// Look up the effective binding metadata for a column cid. Missing entries
/// fall back to physical provenance derived from the RQ column origin.
fn Resolver::binding_for_cid(self : Resolver, cid : Int32) -> FieldBinding {
  match self.field_bindings.get(cid) {
    Some(binding) => binding
    None =>
      if cid >= 0 && cid < self.columns.length() {
        match self.columns[cid].origin {
          TableColumn(_, tref_id, _) => {
            let backed = self.schema_tref_cols.contains(tref_id)
            field_binding_new(PhysicalSource, backed, backed, [])
          }
          TableWildcard(_, tref_id) =>
            field_binding_new(
              PhysicalSource,
              self.schema_tref_cols.contains(tref_id),
              false,
              [],
            )
          _ => field_binding_new(PhysicalSource, false, false, [])
        }
      } else {
        field_binding_new(PhysicalSource, false, false, [])
      }
  }
}

///|
/// Whether the current frame carries schema/structured field certainty
/// evidence derived from its own sources (never from unrelated resolver state).
fn Resolver::frame_has_schema_evidence(
  self : Resolver,
  columns : Array[FrameColumn],
) -> Bool {
  for col in columns {
    match col {
      Single(_, cid, _) =>
        if self.binding_for_cid(cid).schema_backed {
          return true
        }
      All(_, _, _, _) => ()
    }
  }
  false
}

///|
/// Whether the current frame carries external catalog evidence from its own
/// sources (never from unrelated resolver state or from inline Literal shape).
fn Resolver::frame_has_catalog_evidence(
  self : Resolver,
  columns : Array[FrameColumn],
) -> Bool {
  for col in columns {
    match col {
      Single(_, cid, _) =>
        if self.binding_for_cid(cid).catalog_backed {
          return true
        }
      All(_, _, _, _) => ()
    }
  }
  false
}

///|
/// Binding created by an explicit user action (`derive`, `select` alias,
/// aggregate output) in `frame_columns`: it resolves
/// every wildcard origin visible in that relation at creation time.
fn Resolver::user_binding_for_frame(
  self : Resolver,
  frame_columns : Array[FrameColumn],
) -> FieldBinding {
  field_binding_new(
    UserBinding,
    self.frame_has_schema_evidence(frame_columns),
    self.frame_has_catalog_evidence(frame_columns),
    self.origins_in_columns(frame_columns),
  )
}

///|
/// Binding for a freshly materialized physical column (known schema column or
/// an on-demand column from an unknown-schema wildcard).
fn physical_binding(schema_backed : Bool) -> FieldBinding {
  field_binding_new(PhysicalSource, schema_backed, false, [])
}

///|
fn Resolver::set_field_binding(
  self : Resolver,
  cid : Int32,
  binding : FieldBinding,
) -> Unit {
  self.field_bindings.set(cid, binding)
}

///|
/// Whether one pre-loop slot carries propagated external catalog evidence.
/// Consumes the explicit `FieldBinding.catalog_backed` fact established at the
/// source and preserved by export/instantiation rather than re-guessing from
/// the current RQ `ColumnOrigin` node kind.
fn Resolver::slot_catalog_backed(self : Resolver, col : FrameColumn) -> Bool {
  match col {
    Single(_, cid, _) => self.binding_for_cid(cid).catalog_backed
    All(_, _, _, _) => false
  }
}

///|
/// Apply an exported `RelationExport` contract to an already allocated ordered
/// column list of a fresh physical relation instance (used by LOOP `self_ref`).
/// Wildcard groups are remapped to fresh per-group origin identities shared by
/// slots belonging to the same wildcard group, never copied from the old frame.
fn Resolver::bind_recursive_input_columns(
  self : Resolver,
  source_export : RelationExport,
  target_columns : Array[FrameColumn],
  table_ref_id : Int32,
  catalog_flags : Array[Bool],
) -> Unit {
  let group_origins : Array[Int32] = []
  for _ in 0..<source_export.wildcard_group_count {
    group_origins.push(self.alloc_origin_id())
  }
  let tref_origins : Array[Int32] = []
  for i, fc in target_columns {
    let slot : ExportSlot? = if i < source_export.slots.length() {
      Some(source_export.slots[i])
    } else {
      None
    }
    match fc {
      Single(_, cid, _) => {
        let binding = match slot {
          Some(ExportSingle(resolved_groups, schema_backed, catalog_backed, _)) => {
            let mapped : Array[Int32] = []
            for group in resolved_groups {
              if group >= 0 &&
                group < group_origins.length() &&
                !mapped.contains(group_origins[group]) {
                mapped.push(group_origins[group])
              }
            }
            let sb = if i < catalog_flags.length() && catalog_flags[i] {
              schema_backed
            } else {
              false
            }
            field_binding_new(ExportedBinding, sb, catalog_backed && sb, mapped)
          }
          _ => physical_binding(false)
        }
        self.set_field_binding(cid, binding)
      }
      All(_, _, _, wc_cid) => {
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
      }
    }
  }
  if !tref_origins.is_empty() {
    self.tref_wildcard_origins.set(table_ref_id, tref_origins)
  }
}

///|
/// Explicitly register `FieldBinding` facts for LOOP output `LoopCol` columns.
/// A named LoopCol keeps structured schema certainty only when both recursive
/// branch bindings carry it (`ib.schema_backed && sb.schema_backed`), and never
/// inherits wildcard-shadowing rights over origins outside both branches.
/// Fresh `LoopWildcard` columns own fresh origin identities independent of both
/// the initial input instance and the recursive `self_ref` instance.
fn Resolver::bind_loop_output_columns(
  self : Resolver,
  loop_tref_id : Int32,
  pairs : Array[(Int32, Int32, Int32, Bool)],
  initial_frame : Frame,
  step_frame : Frame,
  out_columns : Array[FrameColumn],
) -> Unit {
  let init_wcs : Array[Int32] = []
  for col in initial_frame.columns {
    match col {
      All(_, _, _, wc_cid) => init_wcs.push(wc_cid)
      Single(_, _, _) => ()
    }
  }
  let step_wcs : Array[Int32] = []
  for col in step_frame.columns {
    match col {
      All(_, _, _, wc_cid) => step_wcs.push(wc_cid)
      Single(_, _, _) => ()
    }
  }
  let out_wc_origins : Array[Int32] = []
  for col in out_columns {
    match col {
      All(_, _, _, out_wc) => {
        let origin = self.origin_for_wildcard(out_wc)
        out_wc_origins.push(origin)
        self.set_field_binding(
          out_wc,
          field_binding_new(WildcardSource, false, false, []),
        )
      }
      Single(_, _, _) => ()
    }
  }
  if !out_wc_origins.is_empty() {
    let distinct_origins : Array[Int32] = []
    for o in out_wc_origins {
      if !distinct_origins.contains(o) {
        distinct_origins.push(o)
      }
    }
    self.tref_wildcard_origins.set(loop_tref_id, distinct_origins)
  }
  for pair in pairs {
    let (out_cid, i_cid, s_cid, catalog_flag) = pair
    let ib = self.binding_for_cid(i_cid)
    let sb = self.binding_for_cid(s_cid)
    let schema_backed = ib.schema_backed && sb.schema_backed && catalog_flag
    let catalog_backed = ib.catalog_backed && sb.catalog_backed && catalog_flag
    let resolved : Array[Int32] = []
    for k in 0..<out_wc_origins.length() {
      let i_origin = if k < init_wcs.length() {
        self.origin_for_wildcard(init_wcs[k])
      } else {
        -1
      }
      let s_origin = if k < step_wcs.length() {
        self.origin_for_wildcard(step_wcs[k])
      } else {
        -1
      }
      if i_origin >= 0 &&
        s_origin >= 0 &&
        ib.resolved_origins.contains(i_origin) &&
        sb.resolved_origins.contains(s_origin) &&
        !resolved.contains(out_wc_origins[k]) {
        resolved.push(out_wc_origins[k])
      }
    }
    self.set_field_binding(
      out_cid,
      field_binding_new(
        ExportedBinding,
        schema_backed,
        catalog_backed,
        resolved,
      ),
    )
  }
}

///|
/// Build an immutable rel_export contract strictly aligned with `frame.columns`.
/// Wildcard origin identities are mapped to relation-local wildcard groups;
/// only resolved origins that are still visible in the exported frame are
/// retained.
fn Resolver::export_from_frame(
  self : Resolver,
  frame : Frame,
) -> RelationExport {
  let group_of : Map[Int32, Int32] = Map([])
  let mut next_group : Int32 = 0
  // Pass 1: assign a group index to each distinct visible wildcard origin.
  for col in frame.columns {
    match col {
      All(_, _, _, wc_cid) => {
        let origin = self.origin_for_wildcard(wc_cid)
        if !group_of.contains(origin) {
          group_of.set(origin, next_group)
          next_group += 1
        }
      }
      Single(_, _, _) => ()
    }
  }
  // Pass 2: produce aligned slots.
  let slots : Array[ExportSlot] = []
  for col in frame.columns {
    match col {
      Single(name, cid, _) => {
        let binding = self.binding_for_cid(cid)
        let resolved_groups : Array[Int32] = []
        for origin in binding.resolved_origins {
          match group_of.get(origin) {
            Some(group) =>
              if !resolved_groups.contains(group) {
                resolved_groups.push(group)
              }
            None => ()
          }
        }
        let _ = name
        slots.push(
          ExportSingle(
            resolved_groups,
            binding.schema_backed,
            binding.catalog_backed,
            binding.provenance,
          ),
        )
      }
      All(_, _, _, wc_cid) => {
        let origin = self.origin_for_wildcard(wc_cid)
        let group = match group_of.get(origin) {
          Some(g) => g
          None => 0
        }
        slots.push(ExportWildcard(group))
      }
    }
  }
  { slots, wildcard_group_count: next_group, }
}

///|
/// Default rel_export contract for relations that were not produced by a resolver
/// pipeline frame (external tables, inline literals, `from_text`, file reads).
fn default_relation_export(
  columns : Array[@rq.RelationColumn],
  schema_backed : Bool,
  catalog_backed : Bool,
) -> RelationExport {
  let slots : Array[ExportSlot] = []
  let mut next_group : Int32 = 0
  for col in columns {
    match col {
      Single(_) =>
        slots.push(
          ExportSingle(
            [],
            schema_backed,
            catalog_backed && schema_backed,
            PhysicalSource,
          ),
        )
      Wildcard => {
        slots.push(ExportWildcard(next_group))
        next_group += 1
      }
    }
  }
  { slots, wildcard_group_count: next_group, }
}

///|
fn Resolver::export_for_table(self : Resolver, tid : Int32) -> RelationExport {
  match self.relation_exports.get(tid) {
    Some(rel_export) => rel_export
    None => {
      let decl = self.tables[tid]
      // Establish (schema_backed, catalog_backed) evidence at the true source:
      // only closed external catalog tables establish external catalog evidence.
      // Inline Literal keeps its structured `schema_backed=true` contract without
      // claiming external catalog provenance.
      let (schema_backed, catalog_backed) = match decl.relation.kind {
        ExternRef(_) => {
          let mut closed = true
          let mut has_column = false
          for rc in decl.relation.columns {
            match rc {
              Single(_) => has_column = true
              Wildcard => closed = false
            }
          }
          let backed = closed && has_column
          (backed, backed)
        }
        Literal(_, _) => (true, false)
        _ => (false, false)
      }
      let rel_export = default_relation_export(
        decl.relation.columns,
        schema_backed,
        catalog_backed,
      )
      self.relation_exports.set(tid, rel_export)
      rel_export
    }
  }
}

///|
/// Whether two column cids are differently-allocated representations of the
/// same exported TableRef instance physical column (e.g. duplicate exported
/// names re-instantiated from one LET relation). Such collisions must keep
/// both candidate bindings visible instead of applying alias-last demotion.
fn Resolver::same_table_ref_source(
  self : Resolver,
  a : Int32,
  b : Int32,
) -> Bool {
  match (self.columns[a].origin, self.columns[b].origin) {
    (TableColumn(t1, r1, _), TableColumn(t2, r2, _)) => t1 == t2 && r1 == r2
    _ => false
  }
}

///|
/// Qualified source slot owned by a logical qualifier instance. Every slot
/// carries its own physical origin metadata `(table_id, table_ref_id)` so a
/// multi-source logical output never collapses all slots onto the first frame
/// input. A computed/constant slot has no single physical origin and records
/// `(-1, -1)`; its value lineage is carried by the column registry instead.
priv enum SourceSlot {
  /// `(name, cid, table_id, table_ref_id)`
  SourceField(String?, Int32, Int32, Int32)
  /// `(wildcard_cid, table_id, table_ref_id)`
  SourceWildcard(Int32, Int32, Int32)
}

///|
/// Private derive-scope context installed only while lowering one `derive`
/// tuple. `entry_bindings` is an immutable snapshot of stage-entry name
/// decisions; `wildcard_refs` records physical columns materialized from OPEN
/// wildcards earlier in the same tuple for legacy open-input compatibility.
priv struct DeriveStage {
  entry_bindings : Map[String, FrameLookup]
  wildcard_refs : Map[Int32, Bool]
}
