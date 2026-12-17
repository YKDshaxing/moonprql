///|
/// Catch any unexpected JS runtime error (such as `RangeError` from deeply
/// nested expressions during recursive JSON serialization) right at the
/// direct ESM export boundary so callers always receive valid JSON.
extern "js" fn js_safe_invoke(
  f : () -> String,
  on_error : (String) -> String,
) -> String =
  #| (f, on_error) => {
  #|   try {
  #|     return f();
  #|   } catch (e) {
  #|     const msg = (e && typeof e === "object" && "message" in e)
  #|       ? String(e.message)
  #|       : String(e);
  #|     return on_error(msg);
  #|   }
  #| }

///|
/// Validate a JS numeric limit argument at the direct ESM export boundary.
/// Rejects `NaN`, `Infinity`, floats, out-of-int32 numbers, and non-numbers by
/// returning `-1` so `build_effective_limits` emits structured `invalid_limit` JSON.
extern "js" fn js_validate_int_arg(v : Int32) -> Int32 =
  #| (v) => (typeof v === "number" && Number.isInteger(v) && v >= -2147483648 && v <= 2147483647) ? v : -1

///|
/// Check that a JS string argument passed across direct ESM boundary is genuinely a string.
extern "js" fn js_is_string_arg(v : String) -> Bool =
  #| (v) => typeof v === "string"

///|
/// Normalize a JS boolean argument at the direct ESM export boundary.
extern "js" fn js_coerce_bool_arg(v : Bool) -> Bool =
  #| (v) => Boolean(v)

///|
fn write_json_string(sb : StringBuilder, s : String) -> Unit {
  sb.write_char('"')
  for ch in s {
    let code = ch.to_int()
    match ch {
      '"' => sb.write_string("\\\"")
      '\\' => sb.write_string("\\\\")
      '\n' => sb.write_string("\\n")
      '\r' => sb.write_string("\\r")
      '\t' => sb.write_string("\\t")
      '\b' => sb.write_string("\\b")
      '\u{000C}' => sb.write_string("\\f")
      _ if code < 0x20 => {
        let hi = (code >> 4) & 0xF
        let lo = code & 0xF
        let hex_digit = fn(d : Int32) -> Char {
          if d < 10 {
            ('0'.to_int() + d).unsafe_to_char()
          } else {
            ('a'.to_int() + d - 10).unsafe_to_char()
          }
        }
        sb.write_string("\\u00")
        sb.write_char(hex_digit(hi))
        sb.write_char(hex_digit(lo))
      }
      _ => sb.write_char(ch)
    }
  }
  sb.write_char('"')
}

///|
fn write_json_opt_string(sb : StringBuilder, opt : String?) -> Unit {
  match opt {
    Some(v) => write_json_string(sb, v)
    None => sb.write_string("null")
  }
}

///|
fn write_json_string_array(sb : StringBuilder, items : Array[String]) -> Unit {
  sb.write_char('[')
  for i in 0..<items.length() {
    if i > 0 {
      sb.write_char(',')
    }
    write_json_string(sb, items[i])
  }
  sb.write_char(']')
}

///|
fn char_utf8_bytes(ch : Char) -> Int32 {
  let code = ch.to_int()
  if code <= 0x7F {
    1
  } else if code <= 0x7FF {
    2
  } else if code <= 0xFFFF {
    3
  } else {
    4
  }
}

///|
fn char_utf16_units(ch : Char) -> Int32 {
  if ch.to_int() > 0xFFFF {
    2
  } else {
    1
  }
}

///|
/// Convert a UTF-8 byte `Span` into a zero-based half-open `{byte_start, byte_end,
/// utf16_start, utf16_end}` plus 1-based Unicode scalar `{start_line, start_col,
/// end_line, end_col}` coordinates consistent with `@syntax.position_at`.
fn write_mapped_span_json(
  sb : StringBuilder,
  source : String,
  span : @syntax.Span,
) -> Unit {
  let mut total_bytes = 0
  let mut total_utf16 = 0
  for ch in source {
    total_bytes += char_utf8_bytes(ch)
    total_utf16 += char_utf16_units(ch)
  }
  let byte_start = if span.start < 0 {
    0
  } else if span.start > total_bytes {
    total_bytes
  } else {
    span.start
  }
  let byte_end = if span.end < byte_start {
    byte_start
  } else if span.end > total_bytes {
    total_bytes
  } else {
    span.end
  }
  let mut cur_byte = 0
  let mut cur_utf16 = 0
  let mut utf16_start = total_utf16
  let mut utf16_end = total_utf16
  let mut found_start = false
  let mut found_end = false
  for ch in source {
    if !found_start && cur_byte >= byte_start {
      utf16_start = cur_utf16
      found_start = true
    }
    if !found_end && cur_byte >= byte_end {
      utf16_end = cur_utf16
      found_end = true
      break
    }
    cur_byte += char_utf8_bytes(ch)
    cur_utf16 += char_utf16_units(ch)
  }
  if !found_start {
    utf16_start = total_utf16
  }
  if !found_end {
    utf16_end = total_utf16
  }
  if utf16_end < utf16_start {
    utf16_end = utf16_start
  }
  let start_pos = @syntax.position_at(source, byte_start)
  let end_pos = @syntax.position_at(source, byte_end)
  sb.write_string("{\"byte_start\":")
  sb.write_string(byte_start.to_string())
  sb.write_string(",\"byte_end\":")
  sb.write_string(byte_end.to_string())
  sb.write_string(",\"utf16_start\":")
  sb.write_string(utf16_start.to_string())
  sb.write_string(",\"utf16_end\":")
  sb.write_string(utf16_end.to_string())
  sb.write_string(",\"start_line\":")
  sb.write_string(start_pos.line.to_string())
  sb.write_string(",\"start_col\":")
  sb.write_string(start_pos.column.to_string())
  sb.write_string(",\"end_line\":")
  sb.write_string(end_pos.line.to_string())
  sb.write_string(",\"end_col\":")
  sb.write_string(end_pos.column.to_string())
  sb.write_char('}')
}

///|
fn write_studio_error_json(
  sb : StringBuilder,
  stage : String,
  code : String,
  message : String,
  hint : String?,
  rendered : String?,
  source : String?,
  span : @syntax.Span?,
) -> Unit {
  sb.write_string("{\"stage\":")
  write_json_string(sb, stage)
  sb.write_string(",\"code\":")
  write_json_string(sb, code)
  sb.write_string(",\"message\":")
  write_json_string(sb, message)
  sb.write_string(",\"hint\":")
  write_json_opt_string(sb, hint)
  sb.write_string(",\"rendered\":")
  write_json_opt_string(sb, rendered)
  sb.write_string(",\"span\":")
  match (source, span) {
    (Some(src), Some(sp)) => write_mapped_span_json(sb, src, sp)
    _ => sb.write_string("null")
  }
  sb.write_char('}')
}

///|
priv struct OptionError {
  code : String
  message : String
  hint : String?
}

///|
fn build_effective_limits(
  max_source_bytes : Int32,
  max_expansion_steps : Int32,
  max_cte_count : Int32,
) -> Result[@rq.CompileLimits, OptionError] {
  let def = @rq.CompileLimits::default()
  let eff_source_bytes = if max_source_bytes == 0 {
    def.parse.max_source_bytes
  } else if max_source_bytes < 0 ||
    max_source_bytes > STUDIO_HARD_MAX_SOURCE_BYTES {
    return Err({
      code: "invalid_limit",
      message: "max_source_bytes must be 0 (default) or in 1..\{STUDIO_HARD_MAX_SOURCE_BYTES}, got \{max_source_bytes}",
      hint: Some(
        "pass 0 for the default limit or a positive integer within the safe ceiling",
      ),
    })
  } else {
    max_source_bytes
  }
  let eff_steps = if max_expansion_steps == 0 {
    def.max_expansion_steps
  } else if max_expansion_steps < 0 ||
    max_expansion_steps > STUDIO_HARD_MAX_EXPANSION_STEPS {
    return Err({
      code: "invalid_limit",
      message: "max_expansion_steps must be 0 (default) or in 1..\{STUDIO_HARD_MAX_EXPANSION_STEPS}, got \{max_expansion_steps}",
      hint: Some(
        "pass 0 for the default limit or a positive integer within the safe ceiling",
      ),
    })
  } else {
    max_expansion_steps
  }
  let eff_ctes = if max_cte_count == 0 {
    def.max_cte_count
  } else if max_cte_count < 0 || max_cte_count > STUDIO_HARD_MAX_CTE_COUNT {
    return Err({
      code: "invalid_limit",
      message: "max_cte_count must be 0 (default) or in 1..\{STUDIO_HARD_MAX_CTE_COUNT}, got \{max_cte_count}",
      hint: Some(
        "pass 0 for the default limit or a positive integer within the safe ceiling",
      ),
    })
  } else {
    max_cte_count
  }
  Ok({
    ..def,
    parse: { ..def.parse, max_source_bytes: eff_source_bytes, },
    max_expansion_steps: eff_steps,
    max_cte_count: eff_ctes,
  })
}

///|
fn parse_optional_dialect(
  target : String,
) -> Result[@sql.Dialect?, OptionError] {
  if target.is_empty() {
    return Ok(None)
  }
  match @sql.parse_target_option(target) {
    Ok(d) => Ok(d)
    Err(e) => Err({ code: e.code.as_str(), message: e.message, hint: e.hint, })
  }
}

///|
fn all_sql_dialects() -> Array[@sql.Dialect] {
  [
    Generic,
    Sqlite,
    Postgres,
    Mysql,
    Duckdb,
    Clickhouse,
    Bigquery,
    Ansi,
    Mssql,
    Snowflake,
    Redshift,
    Glaredb,
    Oracle,
  ]
}

///|
fn make_analyze_envelope(
  ok : Bool,
  stage : String,
  dialect : String?,
  limits_json : String?,
  sql : String?,
  formatted_prql : String?,
  pl_ast_json : String?,
  rq_ir_json : String?,
  sql_plan_json : String?,
  lineage_json : String?,
  error_json : String?,
) -> String {
  let sb = StringBuilder()
  sb.write_string("{\"ok\":")
  sb.write_string(if ok { "true" } else { "false" })
  sb.write_string(",\"stage\":")
  write_json_string(sb, stage)
  sb.write_string(",\"dialect\":")
  write_json_opt_string(sb, dialect)
  sb.write_string(",\"limits\":")
  match limits_json {
    Some(raw) => sb.write_string(raw)
    None => sb.write_string("null")
  }
  sb.write_string(",\"sql\":")
  write_json_opt_string(sb, sql)
  sb.write_string(",\"formatted_prql\":")
  write_json_opt_string(sb, formatted_prql)
  sb.write_string(",\"pl_ast\":")
  match pl_ast_json {
    Some(raw) => sb.write_string(raw)
    None => sb.write_string("null")
  }
  sb.write_string(",\"rq_ir\":")
  match rq_ir_json {
    Some(raw) => sb.write_string(raw)
    None => sb.write_string("null")
  }
  sb.write_string(",\"sql_plan\":")
  match sql_plan_json {
    Some(raw) => sb.write_string(raw)
    None => sb.write_string("null")
  }
  sb.write_string(",\"lineage\":")
  match lineage_json {
    Some(raw) => sb.write_string(raw)
    None => sb.write_string("null")
  }
  sb.write_string(",\"error\":")
  match error_json {
    Some(raw) => sb.write_string(raw)
    None => sb.write_string("null")
  }
  sb.write_char('}')
  sb.to_string()
}

///|
fn runtime_error_json(msg : String) -> String {
  let eb = StringBuilder()
  write_studio_error_json(
    eb,
    "internal",
    "runtime_error",
    msg,
    Some("simplify deeply nested expressions or reduce input complexity"),
    None,
    None,
    None,
  )
  eb.to_string()
}

///|
fn studio_info_impl() -> String {
  let sb = StringBuilder()
  sb.write_string("{\"ok\":true,\"version\":")
  write_json_string(sb, @moonprql.version())
  sb.write_string(",\"dialects\":")
  write_json_string_array(sb, @moonprql.sql_targets())
  sb.write_string(",\"semantic_targets\":")
  write_json_string_array(sb, @moonprql.semantic_targets())
  sb.write_string(",\"limits_default\":")
  sb.write_string(@rq.CompileLimits::default().to_json())
  sb.write_string(",\"limits_ceiling\":{\"max_source_bytes\":")
  sb.write_string(STUDIO_HARD_MAX_SOURCE_BYTES.to_string())
  sb.write_string(",\"max_tokens\":")
  sb.write_string(STUDIO_HARD_MAX_TOKENS.to_string())
  sb.write_string(",\"max_ast_nodes\":")
  sb.write_string(STUDIO_HARD_MAX_AST_NODES.to_string())
  sb.write_string(",\"max_parse_depth\":")
  sb.write_string(STUDIO_HARD_MAX_PARSE_DEPTH.to_string())
  sb.write_string(",\"max_call_depth\":")
  sb.write_string(STUDIO_HARD_MAX_CALL_DEPTH.to_string())
  sb.write_string(",\"max_expansion_steps\":")
  sb.write_string(STUDIO_HARD_MAX_EXPANSION_STEPS.to_string())
  sb.write_string(",\"max_cte_count\":")
  sb.write_string(STUDIO_HARD_MAX_CTE_COUNT.to_string())
  sb.write_string(",\"max_output_bytes\":")
  sb.write_string(STUDIO_HARD_MAX_OUTPUT_BYTES.to_string())
  sb.write_string("},\"policies_default\":")
  sb.write_string(
    policies_to_json(
      @semantic.SemanticPolicy::default(),
      @sql.SqlPolicy::default(),
    ),
  )
  sb.write_string(",\"presets\":[")
  let presets = studio_presets()
  for i in 0..<presets.length() {
    let p = presets[i]
    if i > 0 {
      sb.write_char(',')
    }
    sb.write_string("{\"id\":")
    write_json_string(sb, p.id)
    sb.write_string(",\"title\":")
    write_json_string(sb, p.title)
    sb.write_string(",\"category\":")
    write_json_string(sb, p.category)
    sb.write_string(",\"description\":")
    write_json_string(sb, p.description)
    sb.write_string(",\"default_dialect\":")
    write_json_string(sb, p.default_dialect)
    sb.write_string(",\"expect_blocked\":")
    sb.write_string(if p.expect_blocked { "true" } else { "false" })
    sb.write_string(",\"expected_error_code\":")
    write_json_opt_string(sb, p.expected_error_code)
    sb.write_string(",\"default_options\":")
    match p.default_options_json {
      Some(raw) => sb.write_string(raw)
      None => sb.write_string("null")
    }
    sb.write_string(",\"source\":")
    write_json_string(sb, p.source)
    sb.write_char('}')
  }
  sb.write_string("]}")
  sb.to_string()
}

///|
fn studio_analyze_impl(
  source : String,
  target : String,
  compact : Bool,
  signature_comment : Bool,
  max_source_bytes : Int32,
  max_expansion_steps : Int32,
  max_cte_count : Int32,
) -> String {
  if !js_is_string_arg(source) || !js_is_string_arg(target) {
    let eb = StringBuilder()
    write_studio_error_json(
      eb,
      "options",
      "invalid_argument",
      "source and target must be strings",
      Some("pass string values for source and target"),
      None,
      None,
      None,
    )
    return make_analyze_envelope(
      false,
      "options",
      None,
      None,
      None,
      None,
      None,
      None,
      None,
      None,
      Some(eb.to_string()),
    )
  }
  let compact_eff = js_coerce_bool_arg(compact)
  let sig_eff = js_coerce_bool_arg(signature_comment)
  let v_source_bytes = js_validate_int_arg(max_source_bytes)
  let v_expansion_steps = js_validate_int_arg(max_expansion_steps)
  let v_cte_count = js_validate_int_arg(max_cte_count)
  let limits = match
    build_effective_limits(v_source_bytes, v_expansion_steps, v_cte_count) {
    Ok(l) => l
    Err(opt_err) => {
      let eb = StringBuilder()
      write_studio_error_json(
        eb,
        "options",
        opt_err.code,
        opt_err.message,
        opt_err.hint,
        None,
        None,
        None,
      )
      return make_analyze_envelope(
        false,
        "options",
        None,
        None,
        None,
        None,
        None,
        None,
        None,
        None,
        Some(eb.to_string()),
      )
    }
  }
  let limits_json = limits.to_json()
  let target_opt = match parse_optional_dialect(target) {
    Ok(d) => d
    Err(opt_err) => {
      let eb = StringBuilder()
      write_studio_error_json(
        eb,
        "options",
        opt_err.code,
        opt_err.message,
        opt_err.hint,
        None,
        None,
        None,
      )
      return make_analyze_envelope(
        false,
        "options",
        None,
        Some(limits_json),
        None,
        None,
        None,
        None,
        None,
        None,
        Some(eb.to_string()),
      )
    }
  }

  let program = match @syntax.parse_with_limits(source, limits.parse) {
    Ok(p) => p
    Err(e) => {
      let eb = StringBuilder()
      write_studio_error_json(
        eb,
        "parse",
        e.code.as_str(),
        e.message,
        e.hint,
        Some(e.render(source)),
        Some(source),
        Some(e.span),
      )
      return make_analyze_envelope(
        false,
        "parse",
        None,
        Some(limits_json),
        None,
        None,
        None,
        None,
        None,
        None,
        Some(eb.to_string()),
      )
    }
  }
  let pl_ast_json = program.to_json()
  let formatted_prql = @syntax.format_program(program)

  let query = match @semantic.resolve_program(program, limits~) {
    Ok(q) => q
    Err(e) => {
      let eb = StringBuilder()
      write_studio_error_json(
        eb,
        "resolve",
        e.code.as_str(),
        e.message,
        e.hint,
        Some(e.render(source)),
        Some(source),
        Some(e.span),
      )
      return make_analyze_envelope(
        false,
        "resolve",
        None,
        Some(limits_json),
        None,
        Some(formatted_prql),
        Some(pl_ast_json),
        None,
        None,
        None,
        Some(eb.to_string()),
      )
    }
  }
  let rq_ir_json = query.to_json()
  let lineage_json = @lineage.analyze(query).to_json()

  let opts : @sql.CompileOptions = {
    target: target_opt,
    format: !compact_eff,
    signature_comment: sig_eff,
    limits,
  }
  match @sql.inspect_query_plan(query, options=opts) {
    Ok(plan) =>
      make_analyze_envelope(
        true,
        "complete",
        Some(plan.dialect.as_str()),
        Some(limits_json),
        Some(plan.full_sql),
        Some(formatted_prql),
        Some(pl_ast_json),
        Some(rq_ir_json),
        Some(plan.to_json()),
        Some(lineage_json),
        None,
      )
    Err(e) => {
      let eb = StringBuilder()
      write_studio_error_json(
        eb,
        "sql",
        e.code.as_str(),
        e.message,
        e.hint,
        Some(e.render(source)),
        Some(source),
        Some(e.span),
      )
      let eff_dialect = match target_opt {
        Some(d) => Some(d.as_str())
        None =>
          match query.def.target {
            Some("sql.any") | Some("any") | None => Some("sql.generic")
            other => other
          }
      }
      make_analyze_envelope(
        false,
        "sql",
        eff_dialect,
        Some(limits_json),
        None,
        Some(formatted_prql),
        Some(pl_ast_json),
        Some(rq_ir_json),
        None,
        Some(lineage_json),
        Some(eb.to_string()),
      )
    }
  }
}

///|
fn studio_format_impl(source : String, max_source_bytes : Int32) -> String {
  if !js_is_string_arg(source) {
    let sb = StringBuilder()
    sb.write_string(
      "{\"ok\":false,\"stage\":\"options\",\"formatted\":null,\"error\":",
    )
    write_studio_error_json(
      sb,
      "options",
      "invalid_argument",
      "source must be a string",
      Some("pass a string value for source"),
      None,
      None,
      None,
    )
    sb.write_char('}')
    return sb.to_string()
  }
  let v_source_bytes = js_validate_int_arg(max_source_bytes)
  let limits = match build_effective_limits(v_source_bytes, 0, 0) {
    Ok(l) => l
    Err(opt_err) => {
      let sb = StringBuilder()
      sb.write_string(
        "{\"ok\":false,\"stage\":\"options\",\"formatted\":null,\"error\":",
      )
      write_studio_error_json(
        sb,
        "options",
        opt_err.code,
        opt_err.message,
        opt_err.hint,
        None,
        None,
        None,
      )
      sb.write_char('}')
      return sb.to_string()
    }
  }
  match @syntax.format_with_limits(source, limits.parse) {
    Ok(formatted) => {
      let sb = StringBuilder()
      sb.write_string("{\"ok\":true,\"stage\":\"complete\",\"formatted\":")
      write_json_string(sb, formatted)
      sb.write_string(",\"error\":null}")
      sb.to_string()
    }
    Err(e) => {
      let sb = StringBuilder()
      sb.write_string(
        "{\"ok\":false,\"stage\":\"parse\",\"formatted\":null,\"error\":",
      )
      write_studio_error_json(
        sb,
        "parse",
        e.code.as_str(),
        e.message,
        e.hint,
        Some(e.render(source)),
        Some(source),
        Some(e.span),
      )
      sb.write_char('}')
      sb.to_string()
    }
  }
}

///|
fn studio_compile_all_dialects_impl(
  source : String,
  compact : Bool,
  signature_comment : Bool,
  max_source_bytes : Int32,
  max_expansion_steps : Int32,
  max_cte_count : Int32,
) -> String {
  if !js_is_string_arg(source) {
    let sb = StringBuilder()
    sb.write_string(
      "{\"ok\":false,\"stage\":\"options\",\"limits\":null,\"results\":[],\"error\":",
    )
    write_studio_error_json(
      sb,
      "options",
      "invalid_argument",
      "source must be a string",
      Some("pass a string value for source"),
      None,
      None,
      None,
    )
    sb.write_char('}')
    return sb.to_string()
  }
  let compact_eff = js_coerce_bool_arg(compact)
  let sig_eff = js_coerce_bool_arg(signature_comment)
  let v_source_bytes = js_validate_int_arg(max_source_bytes)
  let v_expansion_steps = js_validate_int_arg(max_expansion_steps)
  let v_cte_count = js_validate_int_arg(max_cte_count)
  let limits = match
    build_effective_limits(v_source_bytes, v_expansion_steps, v_cte_count) {
    Ok(l) => l
    Err(opt_err) => {
      let sb = StringBuilder()
      sb.write_string(
        "{\"ok\":false,\"stage\":\"options\",\"limits\":null,\"results\":[],\"error\":",
      )
      write_studio_error_json(
        sb,
        "options",
        opt_err.code,
        opt_err.message,
        opt_err.hint,
        None,
        None,
        None,
      )
      sb.write_char('}')
      return sb.to_string()
    }
  }
  let limits_json = limits.to_json()
  let program = match @syntax.parse_with_limits(source, limits.parse) {
    Ok(p) => p
    Err(e) => {
      let sb = StringBuilder()
      sb.write_string("{\"ok\":false,\"stage\":\"parse\",\"limits\":")
      sb.write_string(limits_json)
      sb.write_string(",\"results\":[],\"error\":")
      write_studio_error_json(
        sb,
        "parse",
        e.code.as_str(),
        e.message,
        e.hint,
        Some(e.render(source)),
        Some(source),
        Some(e.span),
      )
      sb.write_char('}')
      return sb.to_string()
    }
  }
  let query = match @semantic.resolve_program(program, limits~) {
    Ok(q) => q
    Err(e) => {
      let sb = StringBuilder()
      sb.write_string("{\"ok\":false,\"stage\":\"resolve\",\"limits\":")
      sb.write_string(limits_json)
      sb.write_string(",\"results\":[],\"error\":")
      write_studio_error_json(
        sb,
        "resolve",
        e.code.as_str(),
        e.message,
        e.hint,
        Some(e.render(source)),
        Some(source),
        Some(e.span),
      )
      sb.write_char('}')
      return sb.to_string()
    }
  }

  let dialects = all_sql_dialects()
  let sb = StringBuilder()
  sb.write_string("{\"ok\":true,\"stage\":\"complete\",\"limits\":")
  sb.write_string(limits_json)
  sb.write_string(",\"results\":[")
  for i in 0..<dialects.length() {
    let d = dialects[i]
    if i > 0 {
      sb.write_char(',')
    }
    let opts : @sql.CompileOptions = {
      target: Some(d),
      format: !compact_eff,
      signature_comment: sig_eff,
      limits,
    }
    sb.write_string("{\"dialect\":")
    write_json_string(sb, d.as_str())
    match @sql.inspect_query_plan(query, options=opts) {
      Ok(plan) => {
        sb.write_string(",\"ok\":true,\"sql\":")
        write_json_string(sb, plan.full_sql)
        sb.write_string(",\"cte_count\":")
        sb.write_string(plan.ctes.length().to_string())
        sb.write_string(",\"is_recursive\":")
        sb.write_string(if plan.is_recursive { "true" } else { "false" })
        sb.write_string(",\"error\":null}")
      }
      Err(e) => {
        sb.write_string(
          ",\"ok\":false,\"sql\":null,\"cte_count\":0,\"is_recursive\":false,\"error\":",
        )
        write_studio_error_json(
          sb,
          "sql",
          e.code.as_str(),
          e.message,
          e.hint,
          Some(e.render(source)),
          Some(source),
          Some(e.span),
        )
        sb.write_char('}')
      }
    }
  }
  sb.write_string("],\"error\":null}")
  sb.to_string()
}

///|
/// Return Studio metadata, supported SQL dialects, default limits, ceilings, and canonical presets.
#export_name("studio_info")
pub fn studio_info() -> String {
  js_safe_invoke(studio_info_impl, fn(msg) {
    let sb = StringBuilder()
    sb.write_string("{\"ok\":false,\"error\":")
    sb.write_string(runtime_error_json(msg))
    sb.write_char('}')
    sb.to_string()
  })
}

///|
/// Run the full Studio pipeline (`PL AST -> RQ IR -> Lineage -> Anchor SQL Plan`) for one target dialect.
/// Pass `target = ""` to respect `prql target:...` header (or default to `sql.generic`).
/// Pass `0` for any limit parameter to use `CompileLimits::default()`.
#export_name("studio_analyze")
pub fn studio_analyze(
  source : String,
  target : String,
  compact : Bool,
  signature_comment : Bool,
  max_source_bytes : Int32,
  max_expansion_steps : Int32,
  max_cte_count : Int32,
) -> String {
  js_safe_invoke(
    fn() {
      studio_analyze_impl(
        source, target, compact, signature_comment, max_source_bytes, max_expansion_steps,
        max_cte_count,
      )
    },
    fn(msg) {
      make_analyze_envelope(
        false,
        "internal",
        None,
        None,
        None,
        None,
        None,
        None,
        None,
        None,
        Some(runtime_error_json(msg)),
      )
    },
  )
}

///|
/// Canonically format PRQL source using the same `max_source_bytes` limit validation as `studio_analyze`.
#export_name("studio_format")
pub fn studio_format(source : String, max_source_bytes : Int32) -> String {
  js_safe_invoke(fn() { studio_format_impl(source, max_source_bytes) }, fn(
    msg,
  ) {
    let sb = StringBuilder()
    sb.write_string(
      "{\"ok\":false,\"stage\":\"internal\",\"formatted\":null,\"error\":",
    )
    sb.write_string(runtime_error_json(msg))
    sb.write_char('}')
    sb.to_string()
  })
}

///|
/// Parse and resolve PRQL once, then compile across all supported SQL dialects using unified effective limits.
/// Per-dialect SQL failures are recorded inside each dialect item without aborting the remaining dialects.
#export_name("studio_compile_all_dialects")
pub fn studio_compile_all_dialects(
  source : String,
  compact : Bool,
  signature_comment : Bool,
  max_source_bytes : Int32,
  max_expansion_steps : Int32,
  max_cte_count : Int32,
) -> String {
  js_safe_invoke(
    fn() {
      studio_compile_all_dialects_impl(
        source, compact, signature_comment, max_source_bytes, max_expansion_steps,
        max_cte_count,
      )
    },
    fn(msg) {
      let sb = StringBuilder()
      sb.write_string(
        "{\"ok\":false,\"stage\":\"internal\",\"limits\":null,\"results\":[],\"error\":",
      )
      sb.write_string(runtime_error_json(msg))
      sb.write_char('}')
      sb.to_string()
    },
  )
}

///|
fn make_analyze_v2_envelope(
  ok : Bool,
  stage : String,
  dialect : String?,
  limits_json : String?,
  policies_json : String?,
  sql : String?,
  formatted_prql : String?,
  pl_ast_json : String?,
  rq_ir_json : String?,
  sql_plan_json : String?,
  lineage_json : String?,
  detailed_lineage_json : String?,
  error_json : String?,
) -> String {
  let sb = StringBuilder()
  sb.write_string("{\"ok\":")
  sb.write_string(if ok { "true" } else { "false" })
  sb.write_string(",\"stage\":")
  write_json_string(sb, stage)
  sb.write_string(",\"dialect\":")
  write_json_opt_string(sb, dialect)
  sb.write_string(",\"limits\":")
  match limits_json {
    Some(raw) => sb.write_string(raw)
    None => sb.write_string("null")
  }
  sb.write_string(",\"policies\":")
  match policies_json {
    Some(raw) => sb.write_string(raw)
    None => sb.write_string("null")
  }
  sb.write_string(",\"sql\":")
  write_json_opt_string(sb, sql)
  sb.write_string(",\"formatted_prql\":")
  write_json_opt_string(sb, formatted_prql)
  sb.write_string(",\"pl_ast\":")
  match pl_ast_json {
    Some(raw) => sb.write_string(raw)
    None => sb.write_string("null")
  }
  sb.write_string(",\"rq_ir\":")
  match rq_ir_json {
    Some(raw) => sb.write_string(raw)
    None => sb.write_string("null")
  }
  sb.write_string(",\"sql_plan\":")
  match sql_plan_json {
    Some(raw) => sb.write_string(raw)
    None => sb.write_string("null")
  }
  sb.write_string(",\"lineage\":")
  match lineage_json {
    Some(raw) => sb.write_string(raw)
    None => sb.write_string("null")
  }
  sb.write_string(",\"detailed_lineage\":")
  match detailed_lineage_json {
    Some(raw) => sb.write_string(raw)
    None => sb.write_string("null")
  }
  sb.write_string(",\"error\":")
  match error_json {
    Some(raw) => sb.write_string(raw)
    None => sb.write_string("null")
  }
  sb.write_char('}')
  sb.to_string()
}

///|
fn studio_analyze_v2_impl(source : String, options_json : String) -> String {
  if !js_is_string_arg(source) || !js_is_string_arg(options_json) {
    let eb = StringBuilder()
    write_studio_error_json(
      eb,
      "options",
      "invalid_argument",
      "source and options_json must be strings",
      Some("pass string values for source and options_json"),
      None,
      None,
      None,
    )
    return make_analyze_v2_envelope(
      false,
      "options",
      None,
      None,
      None,
      None,
      None,
      None,
      None,
      None,
      None,
      None,
      Some(eb.to_string()),
    )
  }
  let v2 = match parse_studio_v2_options(options_json, ScopeAnalyze) {
    Ok(o) => o
    Err(opt_err) => {
      let eb = StringBuilder()
      write_studio_error_json(
        eb,
        "options",
        opt_err.code,
        opt_err.message,
        opt_err.hint,
        None,
        None,
        None,
      )
      return make_analyze_v2_envelope(
        false,
        "options",
        None,
        None,
        None,
        None,
        None,
        None,
        None,
        None,
        None,
        None,
        Some(eb.to_string()),
      )
    }
  }
  let limits_json = v2.limits.to_json()
  let policies_json = policies_to_json(v2.semantic_policy, v2.sql_policy)

  let program = match @syntax.parse_with_limits(source, v2.limits.parse) {
    Ok(p) => p
    Err(e) => {
      let eb = StringBuilder()
      write_studio_error_json(
        eb,
        "parse",
        e.code.as_str(),
        e.message,
        e.hint,
        Some(e.render(source)),
        Some(source),
        Some(e.span),
      )
      return make_analyze_v2_envelope(
        false,
        "parse",
        None,
        Some(limits_json),
        Some(policies_json),
        None,
        None,
        None,
        None,
        None,
        None,
        None,
        Some(eb.to_string()),
      )
    }
  }
  let pl_ast_json = program.to_json()
  let formatted_prql = @syntax.format_program(program)
  if v2.stop_after is StopParse {
    return make_analyze_v2_envelope(
      true,
      "parse",
      None,
      Some(limits_json),
      Some(policies_json),
      None,
      Some(formatted_prql),
      Some(pl_ast_json),
      None,
      None,
      None,
      None,
      None,
    )
  }

  let resolve_opts : @semantic.ResolveOptions = {
    limits: v2.limits,
    policy: v2.semantic_policy,
  }
  let query = match
    @semantic.resolve_program_with_options(program, resolve_opts) {
    Ok(q) => q
    Err(e) => {
      let eb = StringBuilder()
      write_studio_error_json(
        eb,
        "resolve",
        e.code.as_str(),
        e.message,
        e.hint,
        Some(e.render(source)),
        Some(source),
        Some(e.span),
      )
      return make_analyze_v2_envelope(
        false,
        "resolve",
        None,
        Some(limits_json),
        Some(policies_json),
        None,
        Some(formatted_prql),
        Some(pl_ast_json),
        None,
        None,
        None,
        None,
        Some(eb.to_string()),
      )
    }
  }
  let rq_ir_json = query.to_json()
  if v2.stop_after is StopResolve {
    return make_analyze_v2_envelope(
      true,
      "resolve",
      None,
      Some(limits_json),
      Some(policies_json),
      None,
      Some(formatted_prql),
      Some(pl_ast_json),
      Some(rq_ir_json),
      None,
      None,
      None,
      None,
    )
  }

  let (lineage_json, detailed_lineage_json) = if v2.detailed_lineage {
    let det = @lineage.analyze_detailed_with_options(
      query,
      redact_credentials=v2.redact_credentials,
    )
    (det.lineage.to_json(), Some(det.to_json()))
  } else {
    (@lineage.analyze(query).to_json(), None)
  }
  if v2.stop_after is StopLineage {
    return make_analyze_v2_envelope(
      true,
      "lineage",
      None,
      Some(limits_json),
      Some(policies_json),
      None,
      Some(formatted_prql),
      Some(pl_ast_json),
      Some(rq_ir_json),
      None,
      Some(lineage_json),
      detailed_lineage_json,
      None,
    )
  }

  let opts : @sql.CompileOptions = {
    target: v2.target,
    format: !v2.compact,
    signature_comment: v2.signature_comment,
    limits: v2.limits,
  }
  match @sql.inspect_query_plan_with_policy(query, opts, v2.sql_policy) {
    Ok(plan) =>
      make_analyze_v2_envelope(
        true,
        "complete",
        Some(plan.dialect.as_str()),
        Some(limits_json),
        Some(policies_json),
        Some(plan.full_sql),
        Some(formatted_prql),
        Some(pl_ast_json),
        Some(rq_ir_json),
        Some(plan.to_json()),
        Some(lineage_json),
        detailed_lineage_json,
        None,
      )
    Err(e) => {
      let eb = StringBuilder()
      write_studio_error_json(
        eb,
        "sql",
        e.code.as_str(),
        e.message,
        e.hint,
        Some(e.render(source)),
        Some(source),
        Some(e.span),
      )
      let eff_dialect = match v2.target {
        Some(d) => Some(d.as_str())
        None =>
          match query.def.target {
            Some("sql.any") | Some("any") | None => Some("sql.generic")
            other => other
          }
      }
      make_analyze_v2_envelope(
        false,
        "sql",
        eff_dialect,
        Some(limits_json),
        Some(policies_json),
        None,
        Some(formatted_prql),
        Some(pl_ast_json),
        Some(rq_ir_json),
        None,
        Some(lineage_json),
        detailed_lineage_json,
        Some(eb.to_string()),
      )
    }
  }
}

///|
fn studio_compare_v2_impl(source : String, options_json : String) -> String {
  if !js_is_string_arg(source) || !js_is_string_arg(options_json) {
    let sb = StringBuilder()
    sb.write_string(
      "{\"ok\":false,\"stage\":\"options\",\"limits\":null,\"policies\":null,\"results\":[],\"error\":",
    )
    write_studio_error_json(
      sb,
      "options",
      "invalid_argument",
      "source and options_json must be strings",
      Some("pass string values for source and options_json"),
      None,
      None,
      None,
    )
    sb.write_char('}')
    return sb.to_string()
  }
  let v2 = match parse_studio_v2_options(options_json, ScopeCompare) {
    Ok(o) => o
    Err(opt_err) => {
      let sb = StringBuilder()
      sb.write_string(
        "{\"ok\":false,\"stage\":\"options\",\"limits\":null,\"policies\":null,\"results\":[],\"error\":",
      )
      write_studio_error_json(
        sb,
        "options",
        opt_err.code,
        opt_err.message,
        opt_err.hint,
        None,
        None,
        None,
      )
      sb.write_char('}')
      return sb.to_string()
    }
  }
  let limits_json = v2.limits.to_json()
  let policies_json = policies_to_json(v2.semantic_policy, v2.sql_policy)

  let program = match @syntax.parse_with_limits(source, v2.limits.parse) {
    Ok(p) => p
    Err(e) => {
      let sb = StringBuilder()
      sb.write_string("{\"ok\":false,\"stage\":\"parse\",\"limits\":")
      sb.write_string(limits_json)
      sb.write_string(",\"policies\":")
      sb.write_string(policies_json)
      sb.write_string(",\"results\":[],\"error\":")
      write_studio_error_json(
        sb,
        "parse",
        e.code.as_str(),
        e.message,
        e.hint,
        Some(e.render(source)),
        Some(source),
        Some(e.span),
      )
      sb.write_char('}')
      return sb.to_string()
    }
  }
  let resolve_opts : @semantic.ResolveOptions = {
    limits: v2.limits,
    policy: v2.semantic_policy,
  }
  let query = match
    @semantic.resolve_program_with_options(program, resolve_opts) {
    Ok(q) => q
    Err(e) => {
      let sb = StringBuilder()
      sb.write_string("{\"ok\":false,\"stage\":\"resolve\",\"limits\":")
      sb.write_string(limits_json)
      sb.write_string(",\"policies\":")
      sb.write_string(policies_json)
      sb.write_string(",\"results\":[],\"error\":")
      write_studio_error_json(
        sb,
        "resolve",
        e.code.as_str(),
        e.message,
        e.hint,
        Some(e.render(source)),
        Some(source),
        Some(e.span),
      )
      sb.write_char('}')
      return sb.to_string()
    }
  }

  let dialects = all_sql_dialects()
  let sb = StringBuilder()
  sb.write_string("{\"ok\":true,\"stage\":\"complete\",\"limits\":")
  sb.write_string(limits_json)
  sb.write_string(",\"policies\":")
  sb.write_string(policies_json)
  sb.write_string(",\"results\":[")
  for i in 0..<dialects.length() {
    let d = dialects[i]
    if i > 0 {
      sb.write_char(',')
    }
    let opts : @sql.CompileOptions = {
      target: Some(d),
      format: !v2.compact,
      signature_comment: v2.signature_comment,
      limits: v2.limits,
    }
    sb.write_string("{\"dialect\":")
    write_json_string(sb, d.as_str())
    match @sql.inspect_query_plan_with_policy(query, opts, v2.sql_policy) {
      Ok(plan) => {
        sb.write_string(",\"ok\":true,\"sql\":")
        write_json_string(sb, plan.full_sql)
        sb.write_string(",\"cte_count\":")
        sb.write_string(plan.ctes.length().to_string())
        sb.write_string(",\"is_recursive\":")
        sb.write_string(if plan.is_recursive { "true" } else { "false" })
        sb.write_string(",\"error\":null}")
      }
      Err(e) => {
        sb.write_string(
          ",\"ok\":false,\"sql\":null,\"cte_count\":0,\"is_recursive\":false,\"error\":",
        )
        write_studio_error_json(
          sb,
          "sql",
          e.code.as_str(),
          e.message,
          e.hint,
          Some(e.render(source)),
          Some(source),
          Some(e.span),
        )
        sb.write_char('}')
      }
    }
  }
  sb.write_string("],\"error\":null}")
  sb.to_string()
}

///|
fn studio_format_v2_impl(source : String, options_json : String) -> String {
  if !js_is_string_arg(source) || !js_is_string_arg(options_json) {
    let sb = StringBuilder()
    sb.write_string(
      "{\"ok\":false,\"stage\":\"options\",\"limits\":null,\"formatted\":null,\"error\":",
    )
    write_studio_error_json(
      sb,
      "options",
      "invalid_argument",
      "source and options_json must be strings",
      Some("pass string values for source and options_json"),
      None,
      None,
      None,
    )
    sb.write_char('}')
    return sb.to_string()
  }
  let v2 = match parse_studio_v2_options(options_json, ScopeFormat) {
    Ok(o) => o
    Err(opt_err) => {
      let sb = StringBuilder()
      sb.write_string(
        "{\"ok\":false,\"stage\":\"options\",\"limits\":null,\"formatted\":null,\"error\":",
      )
      write_studio_error_json(
        sb,
        "options",
        opt_err.code,
        opt_err.message,
        opt_err.hint,
        None,
        None,
        None,
      )
      sb.write_char('}')
      return sb.to_string()
    }
  }
  let limits_json = v2.limits.to_json()
  match @syntax.format_with_limits(source, v2.limits.parse) {
    Ok(formatted) => {
      let sb = StringBuilder()
      sb.write_string("{\"ok\":true,\"stage\":\"complete\",\"limits\":")
      sb.write_string(limits_json)
      sb.write_string(",\"formatted\":")
      write_json_string(sb, formatted)
      sb.write_string(",\"error\":null}")
      sb.to_string()
    }
    Err(e) => {
      let sb = StringBuilder()
      sb.write_string("{\"ok\":false,\"stage\":\"parse\",\"limits\":")
      sb.write_string(limits_json)
      sb.write_string(",\"formatted\":null,\"error\":")
      write_studio_error_json(
        sb,
        "parse",
        e.code.as_str(),
        e.message,
        e.hint,
        Some(e.render(source)),
        Some(source),
        Some(e.span),
      )
      sb.write_char('}')
      sb.to_string()
    }
  }
}

///|
/// V2 Studio pipeline entry accepting a unified JSON options object covering all
/// 6 compiler policies, all 8 resource limits, `detailed_lineage`, and `stop_after`.
#export_name("studio_analyze_v2")
pub fn studio_analyze_v2(source : String, options_json : String) -> String {
  js_safe_invoke(fn() { studio_analyze_v2_impl(source, options_json) }, fn(
    msg,
  ) {
    make_analyze_v2_envelope(
      false,
      "internal",
      None,
      None,
      None,
      None,
      None,
      None,
      None,
      None,
      None,
      None,
      Some(runtime_error_json(msg)),
    )
  })
}

///|
/// V2 Studio 13-dialect comparison entry accepting a unified JSON options object
/// covering all 6 compiler policies and all 8 resource limits.
#export_name("studio_compare_v2")
pub fn studio_compare_v2(source : String, options_json : String) -> String {
  js_safe_invoke(fn() { studio_compare_v2_impl(source, options_json) }, fn(
    msg,
  ) {
    let sb = StringBuilder()
    sb.write_string(
      "{\"ok\":false,\"stage\":\"internal\",\"limits\":null,\"policies\":null,\"results\":[],\"error\":",
    )
    sb.write_string(runtime_error_json(msg))
    sb.write_char('}')
    sb.to_string()
  })
}

///|
/// V2 Studio canonical formatter entry accepting a unified JSON options object
/// covering all parse resource limits.
#export_name("studio_format_v2")
pub fn studio_format_v2(source : String, options_json : String) -> String {
  js_safe_invoke(fn() { studio_format_v2_impl(source, options_json) }, fn(msg) {
    let sb = StringBuilder()
    sb.write_string(
      "{\"ok\":false,\"stage\":\"internal\",\"limits\":null,\"formatted\":null,\"error\":",
    )
    sb.write_string(runtime_error_json(msg))
    sb.write_char('}')
    sb.to_string()
  })
}
