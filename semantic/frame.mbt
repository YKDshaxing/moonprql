///|
/// A column entry tracked in the current relational pipeline `Frame`.
#derive(Eq, Debug)
pub(all) enum FrameColumn {
  /// Explicit named or anonymous column: `(col_name, cid, table_alias)`.
  Single(String?, Int32, String?)
  /// Unknown-schema wildcard source: `(table_alias, table_id, table_ref_id, wildcard_cid)`.
  All(String?, Int32, Int32, Int32)
}

///|
/// Table reference input contributing columns to a `Frame`.
#derive(Eq, Debug)
pub(all) struct FrameInput {
  alias_name : String?
  table_id : Int32
  table_ref_id : Int32
}

///|
/// Active relational column frame and window/group/sort context propagated
/// through a PRQL pipeline.
#derive(Eq, Debug)
pub(all) struct Frame {
  columns : Array[FrameColumn]
  inputs : Array[FrameInput]
  mut sort : Array[@rq.ColumnSort]
  mut partition : Array[Int32]
  mut window_frame : @rq.WindowFrame?
}

///|
/// Result of looking up a column against a `Frame` (or a `Join` pair of frames).
priv enum FrameLookup {
  FoundSingle(Int32, String?, String?)
  FoundWildcard(Int32, Int32, Int32, String?)
  NotFound
  Ambiguous(String)
}

///|
/// Result of excluding an item in `select !{...}`.
priv enum ExcludeResult {
  Removed
  UnknownWildcardColumn(String)
  NotFound(String)
  Ambiguous(String)
}

///|
fn Frame::empty() -> Frame {
  { columns: [], inputs: [], sort: [], partition: [], window_frame: None, }
}

///|
fn Frame::clone(self : Frame) -> Frame {
  {
    columns: self.columns.copy(),
    inputs: self.inputs.copy(),
    sort: self.sort.copy(),
    partition: self.partition.copy(),
    window_frame: self.window_frame,
  }
}

///|
fn Frame::has_wildcard(self : Frame) -> Bool {
  for col in self.columns {
    match col {
      All(_, _, _, _) => return true
      Single(_, _, _) => ()
    }
  }
  false
}

///|
fn Frame::is_closed(self : Frame) -> Bool {
  !self.has_wildcard()
}

///|
fn Frame::to_select_cids(self : Frame) -> Array[Int32] {
  let cids : Array[Int32] = []
  for col in self.columns {
    match col {
      Single(_, cid, _) => cids.push(cid)
      All(_, _, _, wc_cid) => cids.push(wc_cid)
    }
  }
  cids
}

///|
fn Frame::to_relation_columns(self : Frame) -> Array[@rq.RelationColumn] {
  let cols : Array[@rq.RelationColumn] = []
  for col in self.columns {
    match col {
      Single(name, _, _) => cols.push(Single(name))
      All(_, _, _, _) => cols.push(Wildcard)
    }
  }
  cols
}

///|
/// Look up an explicit `Single` column by unqualified column name.
fn Frame::find_single(self : Frame, col_name : String) -> FrameLookup {
  let mut found : (Int32, String?, String?)? = None
  let mut count : Int32 = 0
  for col in self.columns {
    match col {
      Single(Some(name), cid, alias_name) if name == col_name => {
        count += 1
        found = Some((cid, Some(name), alias_name))
      }
      _ => ()
    }
  }
  if count == 1 {
    match found {
      Some((cid, name, alias_name)) => FoundSingle(cid, name, alias_name)
      None => NotFound
    }
  } else if count > 1 {
    Ambiguous(
      "column `\{col_name}` is ambiguous; qualify it with a table alias",
    )
  } else {
    NotFound
  }
}

///|
/// Look up an unqualified column via `All` wildcard entries only.
/// Deduplicates identical wildcard sources `(table_ref_id, wildcard_cid)` so
/// repeated open-table wildcards (e.g. `select { t.*, t.* }`) do not cause
/// false ambiguity, while distinct table references remain ambiguous.
fn Frame::find_unqualified_wildcard(
  self : Frame,
  col_name : String,
) -> FrameLookup {
  let mut found : (Int32, Int32, Int32, String?)? = None
  let seen_sources : Array[(Int32, Int32)] = []
  for col in self.columns {
    match col {
      All(alias_name, tid, tref_id, wc_cid) => {
        let mut already_seen = false
        for s in seen_sources {
          if s.0 == tref_id && s.1 == wc_cid {
            already_seen = true
            break
          }
        }
        if !already_seen {
          seen_sources.push((tref_id, wc_cid))
          found = Some((tid, tref_id, wc_cid, alias_name))
        }
      }
      Single(_, _, _) => ()
    }
  }
  if seen_sources.length() == 1 {
    match found {
      Some((tid, tref_id, wc_cid, alias_name)) =>
        FoundWildcard(tid, tref_id, wc_cid, alias_name)
      None => NotFound
    }
  } else if seen_sources.length() > 1 {
    Ambiguous(
      "column `\{col_name}` is ambiguous across multiple tables; qualify it with a table alias",
    )
  } else {
    NotFound
  }
}

///|
/// Single-segment column lookup: explicit `Single` takes priority over `All` wildcard.
fn Frame::lookup_unqualified(self : Frame, col_name : String) -> FrameLookup {
  match self.find_single(col_name) {
    NotFound => self.find_unqualified_wildcard(col_name)
    other => other
  }
}

///|
/// Qualified column lookup (`alias.col`): explicit `Single` for `alias` first,
/// otherwise `All` wildcard for `alias`.
fn Frame::lookup_qualified(
  self : Frame,
  alias_name : String,
  col_name : String,
) -> FrameLookup {
  let mut single_found : (Int32, String?, String?)? = None
  let mut single_count : Int32 = 0
  for col in self.columns {
    match col {
      Single(Some(name), cid, Some(a)) if a == alias_name && name == col_name => {
        single_count += 1
        single_found = Some((cid, Some(name), Some(a)))
      }
      _ => ()
    }
  }
  if single_count == 1 {
    match single_found {
      Some((cid, name, a)) => return FoundSingle(cid, name, a)
      None => ()
    }
  } else if single_count > 1 {
    return Ambiguous("column `\{alias_name}.\{col_name}` is ambiguous")
  }
  let mut wc_found : (Int32, Int32, Int32, String?)? = None
  let seen_wc_sources : Array[(Int32, Int32)] = []
  for col in self.columns {
    match col {
      All(Some(a), tid, tref_id, wc_cid) if a == alias_name => {
        let mut already_seen = false
        for s in seen_wc_sources {
          if s.0 == tref_id && s.1 == wc_cid {
            already_seen = true
            break
          }
        }
        if !already_seen {
          seen_wc_sources.push((tref_id, wc_cid))
          wc_found = Some((tid, tref_id, wc_cid, Some(a)))
        }
      }
      _ => ()
    }
  }
  if seen_wc_sources.length() == 1 {
    match wc_found {
      Some((tid, tref_id, wc_cid, a)) => FoundWildcard(tid, tref_id, wc_cid, a)
      None => NotFound
    }
  } else if seen_wc_sources.length() > 1 {
    Ambiguous(
      "table alias `\{alias_name}` is ambiguous; assign distinct aliases in `from`/`join`",
    )
  } else {
    NotFound
  }
}

///|
/// Collect all columns belonging to a specific table alias (for `select alias.*`).
fn Frame::columns_for_alias(
  self : Frame,
  alias_name : String,
) -> Array[FrameColumn] {
  let out : Array[FrameColumn] = []
  for col in self.columns {
    match col {
      Single(_, _, Some(a)) if a == alias_name => out.push(col)
      All(Some(a), _, _, _) if a == alias_name => out.push(col)
      _ => ()
    }
  }
  out
}

///|
/// Look up `(name, table_alias)` for an existing `cid` in the frame (used by `aggregate`).
fn Frame::lookup_cid_info(
  self : Frame,
  target_cid : Int32,
) -> (String?, String?) {
  for col in self.columns {
    match col {
      Single(name, cid, alias_name) if cid == target_cid =>
        return (name, alias_name)
      _ => ()
    }
  }
  (None, None)
}

///|
/// Update the frame in-place for a `derive` item (left-to-right semantics):
/// - If a `Single` with the same name already exists, replace the first occurrence
///   in-place and drop any duplicate `Single` entries with that name.
/// - Otherwise append a new `Single` (which shadows any `All` wildcard in subsequent lookups).
fn Frame::upsert_derived(self : Frame, name : String?, cid : Int32) -> Unit {
  match name {
    None => self.columns.push(Single(None, cid, None))
    Some(col_name) => {
      let mut replaced = false
      let next : Array[FrameColumn] = []
      for col in self.columns {
        match col {
          Single(Some(existing), _, _) if existing == col_name =>
            if !replaced {
              next.push(Single(Some(col_name), cid, None))
              replaced = true
            }
          _ => next.push(col)
        }
      }
      if !replaced {
        next.push(Single(Some(col_name), cid, None))
      }
      self.columns.clear()
      for col in next {
        self.columns.push(col)
      }
    }
  }
}

///|
/// Exclude all columns belonging to `alias_name.*` from the frame.
fn Frame::exclude_alias_wildcard(
  self : Frame,
  alias_name : String,
) -> ExcludeResult {
  let next : Array[FrameColumn] = []
  let mut removed = false
  for col in self.columns {
    match col {
      Single(_, _, Some(a)) if a == alias_name => removed = true
      All(Some(a), _, _, _) if a == alias_name => removed = true
      _ => next.push(col)
    }
  }
  if !removed {
    return NotFound("\{alias_name}.*")
  }
  self.columns.clear()
  for col in next {
    self.columns.push(col)
  }
  Removed
}

///|
/// Exclude an explicit unqualified column from the frame.
/// Refuses to silently ignore columns hidden inside an unknown-schema `All` wildcard.
fn Frame::exclude_unqualified(self : Frame, col_name : String) -> ExcludeResult {
  let mut match_count : Int32 = 0
  for col in self.columns {
    match col {
      Single(Some(name), _, _) if name == col_name => match_count += 1
      _ => ()
    }
  }
  if match_count > 1 {
    return Ambiguous("column `\{col_name}` is ambiguous in `select !{...}`")
  }
  if match_count == 0 {
    if self.has_wildcard() {
      return UnknownWildcardColumn(col_name)
    }
    return NotFound(col_name)
  }
  let next : Array[FrameColumn] = []
  for col in self.columns {
    match col {
      Single(Some(name), _, _) if name == col_name => ()
      _ => next.push(col)
    }
  }
  self.columns.clear()
  for col in next {
    self.columns.push(col)
  }
  Removed
}

///|
/// Exclude an explicit qualified column `alias_name.col_name` from the frame.
/// Refuses to silently ignore columns hidden inside `alias_name.*`.
fn Frame::exclude_qualified(
  self : Frame,
  alias_name : String,
  col_name : String,
) -> ExcludeResult {
  let mut match_count : Int32 = 0
  let mut has_alias_wildcard = false
  for col in self.columns {
    match col {
      Single(Some(name), _, Some(a)) if a == alias_name && name == col_name =>
        match_count += 1
      All(Some(a), _, _, _) if a == alias_name => has_alias_wildcard = true
      _ => ()
    }
  }
  if match_count > 1 {
    return Ambiguous(
      "column `\{alias_name}.\{col_name}` is ambiguous in `select !{...}`",
    )
  }
  if match_count == 0 {
    if has_alias_wildcard {
      return UnknownWildcardColumn("\{alias_name}.\{col_name}")
    }
    return NotFound("\{alias_name}.\{col_name}")
  }
  let next : Array[FrameColumn] = []
  for col in self.columns {
    match col {
      Single(Some(name), _, Some(a)) if a == alias_name && name == col_name =>
        ()
      _ => next.push(col)
    }
  }
  self.columns.clear()
  for col in next {
    self.columns.push(col)
  }
  Removed
}

///|
/// Look up an explicit `Single` column across both sides of a `join` condition.
fn lookup_join_single(
  left : Frame,
  right : Frame,
  col_name : String,
) -> FrameLookup {
  match (left.find_single(col_name), right.find_single(col_name)) {
    (Ambiguous(msg), _) | (_, Ambiguous(msg)) => Ambiguous(msg)
    (FoundSingle(_, _, _), FoundSingle(_, _, _)) =>
      Ambiguous(
        "column `\{col_name}` exists on both sides of join; use `this.\{col_name}`, `that.\{col_name}`, or table aliases",
      )
    (FoundSingle(cid, name, alias_name), NotFound) =>
      FoundSingle(cid, name, alias_name)
    (NotFound, FoundSingle(cid, name, alias_name)) =>
      FoundSingle(cid, name, alias_name)
    _ => NotFound
  }
}

///|
/// Look up an unqualified column across `All` wildcards on both sides of a `join`.
fn lookup_join_wildcard(
  left : Frame,
  right : Frame,
  col_name : String,
) -> FrameLookup {
  match
    (
      left.find_unqualified_wildcard(col_name),
      right.find_unqualified_wildcard(col_name),
    ) {
    (Ambiguous(msg), _) | (_, Ambiguous(msg)) => Ambiguous(msg)
    (FoundWildcard(_, _, _, _), FoundWildcard(_, _, _, _)) =>
      Ambiguous(
        "column `\{col_name}` is ambiguous across both sides of join; use `this.\{col_name}`, `that.\{col_name}`, or table aliases",
      )
    (FoundWildcard(tid, tref_id, wc_cid, alias_name), NotFound) =>
      FoundWildcard(tid, tref_id, wc_cid, alias_name)
    (NotFound, FoundWildcard(tid, tref_id, wc_cid, alias_name)) =>
      FoundWildcard(tid, tref_id, wc_cid, alias_name)
    _ => NotFound
  }
}

///|
/// Qualified lookup inside a `join` condition (`this.col`, `that.col`, or `alias.col`).
fn lookup_join_qualified(
  left : Frame,
  right : Frame,
  alias_name : String,
  col_name : String,
) -> FrameLookup {
  if alias_name == "this" {
    return left.lookup_unqualified(col_name)
  }
  if alias_name == "that" {
    return right.lookup_unqualified(col_name)
  }
  match
    (
      left.lookup_qualified(alias_name, col_name),
      right.lookup_qualified(alias_name, col_name),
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
