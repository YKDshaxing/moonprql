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
/// Inspect live SQL execution dependencies (currently `std.rank` / `std.rank_dense`
/// nested window computes) for a resolved RQ `Query`, resolving each dependency's
/// upstream `SourceRef`s, `$params`, and `s"..."` opacity using the lineage graph.
pub fn inspect_execution_dependencies(
  query : @rq.Query,
) -> Array[ExecutionDependency] {
  let rq_deps = @rq.inspect_rank_execution_deps(query)
  if rq_deps.is_empty() {
    return []
  }
  let analyzer = Analyzer::new(query)
  let _ = analyzer.build_index()
  let out : Array[ExecutionDependency] = []
  for dep in rq_deps {
    let seed_nodes : Array[Int32] = []
    for dcid in dep.dependency_cids {
      seed_nodes.push(analyzer.get_or_create_col_node(dcid, None))
    }
    analyzer.drain_worklist()
    analyzer.mark_graph_anomalies()
    let (sources, _tags, graph_params, graph_opaque, _inc) = analyzer.summarize_from_seeds(
      seed_nodes,
      Direct,
      None,
    )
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
  out
}

///|
/// Analyze a resolved RQ `Query` and produce a `DetailedLineage` preserving
/// `analyze(query)` verbatim while adding validated file sources (with optional
/// URI credential redaction, enabled by default) and live execution dependencies.
pub fn analyze_detailed_with_options(
  query : @rq.Query,
  redact_credentials~ : Bool = true,
) -> DetailedLineage {
  let base_lineage = analyze(query)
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
  let execution_dependencies = inspect_execution_dependencies(query)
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
