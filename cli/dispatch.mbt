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
fn write_span_json(sb : StringBuilder, span : @syntax.Span) -> Unit {
  sb.write_string("{\"start\":")
  sb.write_string(span.start.to_string())
  sb.write_string(",\"end\":")
  sb.write_string(span.end.to_string())
  sb.write_char('}')
}

///|
/// Format a single diagnostic as one NDJSON line (`\n`-terminated) carrying
/// `path` alongside the library's `code`, `message`, `span`, and `hint` fields.
pub fn format_diagnostic_json(
  path : String?,
  code : String,
  message : String,
  span : @syntax.Span?,
  hint : String?,
) -> String {
  let sb = StringBuilder()
  sb.write_string("{\"path\":")
  match path {
    Some(p) => write_json_string(sb, p)
    None => sb.write_string("null")
  }
  sb.write_string(",\"code\":")
  write_json_string(sb, code)
  sb.write_string(",\"message\":")
  write_json_string(sb, message)
  sb.write_string(",\"span\":")
  match span {
    Some(sp) => write_span_json(sb, sp)
    None => sb.write_string("null")
  }
  sb.write_string(",\"hint\":")
  match hint {
    Some(h) => write_json_string(sb, h)
    None => sb.write_string("null")
  }
  sb.write_string("}\n")
  sb.to_string()
}

///|
fn char_utf8_len(ch : Char) -> Int32 {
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
fn utf8_byte_len(s : String) -> Int32 {
  let mut total = 0
  for ch in s {
    total += char_utf8_len(ch)
  }
  total
}

///|
/// Strip at most one leading UTF-8 BOM (`U+FEFF`) from `original` to produce
/// the PRQL body passed to the compiler, parser, resolver, lineage analyzer,
/// formatter, and diagnostic renderer.
fn strip_leading_bom(original : String) -> String {
  if original.is_empty() {
    return original
  }
  let mut is_first = true
  let mut had_bom = false
  let sb = StringBuilder()
  for ch in original {
    if is_first {
      is_first = false
      if ch == '\u{FEFF}' {
        had_bom = true
        continue
      }
      return original
    }
    sb.write_char(ch)
  }
  if had_bom {
    sb.to_string()
  } else {
    original
  }
}

///|
fn find_leading_bom_span(source : String) -> @syntax.Span {
  let mut offset = 0
  for ch in source {
    if ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n' {
      offset += char_utf8_len(ch)
      continue
    }
    if ch == '\u{FEFF}' {
      return @syntax.Span::new(offset, offset + 3)
    }
    break
  }
  @syntax.Span::new(0, 0)
}

///|
fn render_caret_diagnostic(
  code : String,
  message : String,
  span : @syntax.Span,
  hint : String?,
  source : String,
) -> String {
  let start_pos = @syntax.position_at(source, span.start)
  let line_sb = StringBuilder()
  let mut line = 1
  for ch in source {
    if ch == '\n' {
      if line == start_pos.line {
        break
      }
      line += 1
    } else if ch != '\r' && line == start_pos.line {
      line_sb.write_char(ch)
    }
  }
  let line_num = start_pos.line.to_string()
  let gutter_pad = StringBuilder()
  for _ in 0..<line_num.length() {
    gutter_pad.write_char(' ')
  }
  let pad_str = gutter_pad.to_string()
  let caret_pad = StringBuilder()
  for _ in 1..<start_pos.column {
    caret_pad.write_char(' ')
  }
  let out = StringBuilder()
  out.write_string("error[")
  out.write_string(code)
  out.write_string("]: ")
  out.write_string(message)
  out.write_string("\n ")
  out.write_string(pad_str)
  out.write_string("--> line ")
  out.write_string(line_num)
  out.write_string(", column ")
  out.write_string(start_pos.column.to_string())
  out.write_string("\n ")
  out.write_string(pad_str)
  out.write_string(" |\n ")
  out.write_string(line_num)
  out.write_string(" | ")
  out.write_string(line_sb.to_string())
  out.write_string("\n ")
  out.write_string(pad_str)
  out.write_string(" | ")
  out.write_string(caret_pad.to_string())
  out.write_char('^')
  match hint {
    Some(h) => {
      out.write_string("\n ")
      out.write_string(pad_str)
      out.write_string(" = hint: ")
      out.write_string(h)
    }
    None => ()
  }
  out.to_string()
}

///|
fn ensure_trailing_lf(s : String) -> String {
  if s.has_suffix("\n") {
    s
  } else {
    s + "\n"
  }
}

///|
fn format_io_error(path : String, err : IoError, ef : ErrorFormat) -> String {
  match ef {
    Json =>
      format_diagnostic_json(
        Some(path),
        err.code_str(),
        err.message(),
        None,
        None,
      )
    Text => "error[\{err.code_str()}]: \{path}: \{err.message()}\n"
  }
}

///|
fn format_arg_error(err : ArgError) -> String {
  match err.error_format {
    Json =>
      format_diagnostic_json(
        None,
        "invalid_argument",
        err.message,
        None,
        err.hint,
      )
    Text => {
      let sb = StringBuilder()
      sb.write_string("error[invalid_argument]: ")
      sb.write_string(err.message)
      sb.write_char('\n')
      match err.hint {
        Some(h) => {
          sb.write_string("hint: ")
          sb.write_string(h)
          sb.write_char('\n')
        }
        None => ()
      }
      sb.to_string()
    }
  }
}

///|
fn format_rendered_error(
  input : InputSource,
  code : String,
  message : String,
  span : @syntax.Span,
  hint : String?,
  rendered : String,
  ef : ErrorFormat,
) -> String {
  let path = input.display_path()
  match ef {
    Json => format_diagnostic_json(Some(path), code, message, Some(span), hint)
    Text =>
      match input {
        Stdin => ensure_trailing_lf(rendered)
        File(p) => p + ":\n" + ensure_trailing_lf(rendered)
      }
  }
}

///|
fn format_needs_formatting_error(
  input : InputSource,
  ef : ErrorFormat,
) -> String {
  let path = input.display_path()
  let hint = match input {
    Stdin => "run `moonprql fmt` to format standard input"
    File(_) => "run `moonprql fmt --write` to format this file"
  }
  match ef {
    Json =>
      format_diagnostic_json(
        Some(path),
        "needs_formatting",
        "source is not canonically formatted",
        None,
        Some(hint),
      )
    Text => "\{path}: needs formatting\n"
  }
}

///|
/// Write to stdout; on failure attempt stderr AT MOST ONCE (never recursing)
/// and return `Some(EXIT_ERROR)`.
fn emit_stdout(io : CliIo, content : String, ef : ErrorFormat) -> Int32? {
  match (io.write_stdout)(content) {
    Ok(_) => None
    Err(err) => {
      ignore((io.write_stderr)(format_io_error("<stdout>", err, ef)))
      Some(EXIT_ERROR)
    }
  }
}

///|
/// Write to stderr; returns `false` if stderr itself failed (caller exits `1`
/// without attempting any further recursive error reporting).
fn emit_stderr(io : CliIo, content : String) -> Bool {
  match (io.write_stderr)(content) {
    Ok(_) => true
    Err(_) => false
  }
}

///|
priv struct LoadedInput {
  original : String
  source : String
  version : String?
}

///|
/// Read input up to `max_bytes` (raw UTF-8 bytes including any leading BOM),
/// returning `original`, BOM-stripped `source`, and any host file version token.
fn read_input(
  io : CliIo,
  input : InputSource,
  max_bytes : Int32,
) -> Result[LoadedInput, IoError] {
  let snap = match input {
    Stdin =>
      match (io.read_stdin)(max_bytes) {
        Ok(content) => { content, version: None, }
        Err(e) => return Err(e)
      }
    File(path) =>
      match (io.read_file)(path, max_bytes) {
        Ok(s) => s
        Err(e) => return Err(e)
      }
  }
  if utf8_byte_len(snap.content) > max_bytes {
    return Err(TooLarge(max_bytes))
  }
  Ok({
    original: snap.content,
    source: strip_leading_bom(snap.content),
    version: snap.version,
  })
}

///|
/// Format `source` and enforce the canonical UTF-8-without-BOM invariant so
/// double-BOM or whitespace-before-U+FEFF inputs never emit BOM-prefixed output
/// that would silently change meaning on a second `fmt` run.
fn format_canonical(
  input : InputSource,
  source : String,
  parse_limits : @syntax.ParseLimits,
  ef : ErrorFormat,
) -> Result[String, String] {
  match @moonprql.format_with_limits(source, parse_limits) {
    Ok(formatted) =>
      if formatted.has_prefix("\u{FEFF}") {
        let span = find_leading_bom_span(source)
        let msg = "formatted output begins with U+FEFF (BOM), which is ambiguous with a UTF-8 byte order mark"
        let hint = Some(
          "remove the unexpected U+FEFF character at the start of the source",
        )
        let rendered = render_caret_diagnostic(
          "unexpected_bom", msg, span, hint, source,
        )
        Err(
          format_rendered_error(
            input, "unexpected_bom", msg, span, hint, rendered, ef,
          ),
        )
      } else {
        Ok(formatted)
      }
    Err(err) =>
      Err(
        format_rendered_error(
          input,
          err.code.as_str(),
          err.message,
          err.span,
          err.hint,
          err.render(source),
          ef,
        ),
      )
  }
}

///|
fn render_parse_summary(program : @syntax.Program) -> String {
  let sb = StringBuilder()
  sb.write_string("statements: ")
  sb.write_string(program.stmts.length().to_string())
  sb.write_char('\n')
  sb.write_string("comments: ")
  sb.write_string(program.comments.length().to_string())
  sb.write_char('\n')
  for stmt in program.stmts {
    sb.write_string("- ")
    match stmt.kind {
      PrqlHeader(args) => {
        sb.write_string("prql_header (")
        sb.write_string(args.length().to_string())
        sb.write_string(if args.length() == 1 { " arg)" } else { " args)" })
      }
      VarDef(name, _, kind) => {
        let prefix = match kind {
          Let => "let "
          Into => "into "
        }
        sb.write_string(prefix)
        sb.write_string(name)
      }
      ModuleDef(name, stmts) => {
        sb.write_string("module ")
        sb.write_string(name)
        sb.write_string(" (")
        sb.write_string(stmts.length().to_string())
        sb.write_string(if stmts.length() == 1 { " stmt)" } else { " stmts)" })
      }
      TypeDef(name, _) => {
        sb.write_string("type ")
        sb.write_string(name)
      }
      Import(alias_opt, path) => {
        sb.write_string("import ")
        match alias_opt {
          Some(a) => {
            sb.write_string(a)
            sb.write_string(" = ")
          }
          None => ()
        }
        sb.write_string(join_dot(path))
      }
      Query(_) => sb.write_string("query")
    }
    sb.write_char('\n')
  }
  sb.to_string()
}

///|
fn join_dot(parts : Array[String]) -> String {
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
fn relation_kind_label(kind : @rq.RelationKind) -> String {
  match kind {
    ExternRef(path) => "extern_ref(" + join_dot(path) + ")"
    Literal(cols, rows) =>
      "literal(" +
      cols.length().to_string() +
      " cols, " +
      rows.length().to_string() +
      " rows)"
    SString(_) => "s_string"
    Pipeline(transforms) =>
      "pipeline(" + transforms.length().to_string() + " transforms)"
    Loop(_, _, step) =>
      "loop(" + step.length().to_string() + " step transforms)"
  }
}

///|
fn render_resolve_summary(query : @rq.Query) -> String {
  let sb = StringBuilder()
  sb.write_string("target: ")
  match query.def.target {
    Some(t) => sb.write_string(t)
    None => sb.write_string("<default>")
  }
  sb.write_char('\n')
  sb.write_string("tables: ")
  sb.write_string(query.tables.length().to_string())
  sb.write_char('\n')
  for tbl in query.tables {
    sb.write_string("- table[")
    sb.write_string(tbl.id.to_string())
    sb.write_string("]: ")
    match tbl.name {
      Some(n) => sb.write_string(n)
      None => sb.write_string("<anonymous>")
    }
    sb.write_string(" (")
    sb.write_string(relation_kind_label(tbl.relation.kind))
    sb.write_string(")\n")
  }
  // Always report final output columns from `query.relation.columns` (not `query.columns`,
  // which also retains intermediate derived/dropped columns).
  sb.write_string("columns: ")
  sb.write_string(query.relation.columns.length().to_string())
  sb.write_char('\n')
  for col in query.relation.columns {
    sb.write_string("- ")
    match col {
      Single(Some(name)) => sb.write_string(name)
      Single(None) => sb.write_string("<anonymous>")
      Wildcard => sb.write_char('*')
    }
    sb.write_char('\n')
  }
  sb.write_string("relation: ")
  sb.write_string(relation_kind_label(query.relation.kind))
  sb.write_char('\n')
  sb.to_string()
}

///|
fn render_lineage_summary(lin : @lineage.QueryLineage) -> String {
  let sb = StringBuilder()
  sb.write_string("source_tables: ")
  sb.write_string(lin.source_tables.length().to_string())
  sb.write_char('\n')
  for tbl in lin.source_tables {
    sb.write_string("- ")
    if !tbl.path.is_empty() {
      sb.write_string(join_dot(tbl.path))
    } else {
      match tbl.name {
        Some(n) => sb.write_string(n)
        None => sb.write_string("<anonymous>")
      }
    }
    sb.write_string(" (")
    sb.write_string(tbl.kind.as_str())
    sb.write_string(")\n")
  }
  sb.write_string("columns: ")
  sb.write_string(lin.columns.length().to_string())
  sb.write_char('\n')
  for col in lin.columns {
    sb.write_string("- ")
    if col.is_wildcard {
      sb.write_char('*')
    } else {
      match col.name {
        Some(n) => sb.write_string(n)
        None => sb.write_string("<anonymous>")
      }
    }
    sb.write_string(" <- [")
    for i in 0..<col.sources.length() {
      if i > 0 {
        sb.write_string(", ")
      }
      sb.write_string(col.sources[i].qualified_name())
    }
    sb.write_char(']')
    if !col.transforms.is_empty() {
      sb.write_string(" [")
      for i in 0..<col.transforms.length() {
        if i > 0 {
          sb.write_string(", ")
        }
        sb.write_string(col.transforms[i].as_str())
      }
      sb.write_char(']')
    }
    sb.write_char('\n')
  }
  if !lin.predicate_sources.is_empty() {
    sb.write_string("predicate_sources: ")
    sb.write_string(lin.predicate_sources.length().to_string())
    sb.write_char('\n')
    for src in lin.predicate_sources {
      sb.write_string("- ")
      sb.write_string(src.qualified_name())
      sb.write_char('\n')
    }
  }
  sb.to_string()
}

///|
fn render_detailed_lineage_summary(det : @lineage.DetailedLineage) -> String {
  let sb = StringBuilder()
  sb.write_string(render_lineage_summary(det.lineage))
  sb.write_string("file_sources: ")
  sb.write_string(det.file_sources.length().to_string())
  sb.write_char('\n')
  for fs in det.file_sources {
    sb.write_string("- ")
    sb.write_string(fs.reader)
    sb.write_string(" ")
    sb.write_string(fs.path)
    if fs.credentials_redacted {
      sb.write_string(" [credentials_redacted]")
    }
    sb.write_string(" (columns_known=false, is_opaque=false)\n")
  }
  sb.write_string("execution_dependencies: ")
  sb.write_string(det.execution_dependencies.length().to_string())
  sb.write_char('\n')
  for dep in det.execution_dependencies {
    sb.write_string("- ")
    sb.write_string(dep.kind)
    sb.write_string(" ")
    sb.write_string(dep.operator)
    sb.write_string(" owner_cid=")
    sb.write_string(dep.owner_cid.to_string())
    if dep.has_opaque_sstring {
      sb.write_string(" [opaque_sstring]")
    }
    sb.write_char('\n')
  }
  sb.to_string()
}

///|
fn render_plan_summary(plan : @sql.SqlPlanSummary) -> String {
  let sb = StringBuilder()
  sb.write_string("dialect: ")
  sb.write_string(plan.dialect.as_str())
  sb.write_char('\n')
  sb.write_string("is_recursive: ")
  sb.write_string(if plan.is_recursive { "true" } else { "false" })
  sb.write_char('\n')
  sb.write_string("ctes: ")
  sb.write_string(plan.ctes.length().to_string())
  sb.write_char('\n')
  for cte in plan.ctes {
    sb.write_string("- ")
    sb.write_string(cte.name)
    if cte.materialized {
      sb.write_string(" (materialized)")
    }
    sb.write_char('\n')
  }
  sb.write_string("main_sql:\n")
  sb.write_string(ensure_trailing_lf(plan.main_sql))
  sb.to_string()
}

///|
fn render_targets_json(targets : Array[String]) -> String {
  let sb = StringBuilder()
  sb.write_char('[')
  for i in 0..<targets.length() {
    if i > 0 {
      sb.write_char(',')
    }
    write_json_string(sb, targets[i])
  }
  sb.write_string("]\n")
  sb.to_string()
}

///|
fn render_help(topic : String?) -> String {
  let parse_limit_help = "      --max-source-bytes <N>     Limit input UTF-8 bytes (1..1048576, default 1048576)\n" +
    "      --max-tokens <N>           Limit cumulative lexer tokens (default 100000)\n" +
    "      --max-ast-nodes <N>        Limit PL AST node allocation (default 100000)\n" +
    "      --max-parse-depth <N>      Limit parser & AST expression nesting depth (1..512, default 128)\n"
  let semantic_help = "      --strict-duplicate-aliases Reject duplicate output column aliases during resolution\n" +
    "      --strict-return-types      Enforce strict declared return-type checks on functions\n" +
    "      --first-last-explicit-frames Preserve explicit window frames on first()/last()\n" +
    "      --max-call-depth <N>       Limit nested user function call depth (1..256, default 32)\n" +
    "      --max-expansion-steps <N>  Limit macro/function expansion steps (1..100000, default 4096)\n"
  let sql_help = "      --strict-open-outputs      Reject final outputs whose open wildcard names cannot be proven unique\n" +
    "      --reject-format-specifiers Reject SQL interpolation format specifiers\n" +
    "      --sqlite-profile <MODE>    SQLite math/regexp profile: minimal, math, math-regexp\n" +
    "      --intersect-mode <MODE>    Intersect lowering mode: upstream, bag-all\n" +
    "      --max-cte-count <N>        Limit Anchor-split CTE stages (1..256, default 128)\n" +
    "      --max-output-bytes <N>     Limit generated SQL UTF-8 bytes (1..16777216, default 4194304)\n"
  let schema_help = "      --schema-json <JSON>       Optional closed schema catalog JSON: {\"tables\":[{\"path\":[...],\"columns\":[...]}]}\n"
  match topic {
    Some("compile") =>
      "Usage: moonprql compile [OPTIONS] [FILE|-]\n\n" +
      "Compile a PRQL query into SQL.\n\n" +
      "Options:\n" +
      "  -t, --target <DIALECT>         Override SQL target dialect (e.g. sqlite, sql.postgres, sql.mssql, sql.any)\n" +
      "      --compact                  Emit compact SQL\n" +
      "      --no-signature             Omit the trailing MoonPRQL signature comment\n" +
      "  -o, --output <FILE>            Write SQL to FILE (or `-` for stdout; use `-o=--` for `--`)\n" +
      schema_help +
      semantic_help +
      sql_help +
      parse_limit_help +
      "      --error-format <text|json> Diagnostic output format on stderr (default: text)\n" +
      "  -h, --help                     Show this help message\n"
    Some("plan") =>
      "Usage: moonprql plan [OPTIONS] [FILE|-]\n\n" +
      "Compile a PRQL query and inspect its Anchor-split SQL CTE plan.\n\n" +
      "Options:\n" +
      "  -t, --target <DIALECT>         Override SQL target dialect\n" +
      "      --compact                  Emit compact SQL fragments\n" +
      "      --no-signature             Omit the trailing MoonPRQL signature comment\n" +
      "      --json                     Output deterministic SQL plan summary JSON\n" +
      schema_help +
      semantic_help +
      sql_help +
      parse_limit_help +
      "      --error-format <text|json> Diagnostic output format on stderr (default: text)\n" +
      "  -h, --help                     Show this help message\n"
    Some("parse") =>
      "Usage: moonprql parse [OPTIONS] [FILE|-]\n\n" +
      "Parse a PRQL program into a PL AST.\n\n" +
      "Options:\n" +
      "      --json                     Output deterministic PL AST JSON\n" +
      parse_limit_help +
      "      --error-format <text|json> Diagnostic output format on stderr (default: text)\n" +
      "  -h, --help                     Show this help message\n"
    Some("resolve") =>
      "Usage: moonprql resolve [OPTIONS] [FILE|-]\n\n" +
      "Resolve a PRQL query into database-independent RQ IR.\n\n" +
      "Options:\n" +
      "      --json                     Output deterministic RQ IR JSON\n" +
      schema_help +
      semantic_help +
      parse_limit_help +
      "      --error-format <text|json> Diagnostic output format on stderr (default: text)\n" +
      "  -h, --help                     Show this help message\n"
    Some("lineage") =>
      "Usage: moonprql lineage [OPTIONS] [FILE|-]\n\n" +
      "Analyze output column lineage for a PRQL query.\n\n" +
      "Options:\n" +
      "      --detailed                 Include validated file sources (redacted URIs) and live execution dependencies\n" +
      "      --json                     Output deterministic column lineage JSON\n" +
      schema_help +
      semantic_help +
      parse_limit_help +
      "      --error-format <text|json> Diagnostic output format on stderr (default: text)\n" +
      "  -h, --help                     Show this help message\n"
    Some("fmt") =>
      "Usage: moonprql fmt [OPTIONS] [FILE...]\n\n" +
      "Canonically format PRQL source code as UTF-8 without BOM.\n" +
      "Use LF line endings outside string literals and preserve newlines inside them.\n\n" +
      "Options:\n" +
      "      --check                    Check formatting without modifying files (exit 1 if unformatted)\n" +
      "  -w, --write                    Atomically rewrite unformatted files in place\n" +
      parse_limit_help +
      "      --error-format <text|json> Diagnostic output format on stderr (default: text)\n" +
      "  -h, --help                     Show this help message\n"
    Some("targets") =>
      "Usage: moonprql targets [OPTIONS]\n\n" +
      "List supported SQL target dialects.\n\n" +
      "Options:\n" +
      "      --json                     Output targets as a JSON array\n" +
      "      --error-format <text|json> Diagnostic output format on stderr (default: text)\n" +
      "  -h, --help                     Show this help message\n"
    Some("version") =>
      "Usage: moonprql version [OPTIONS]\n\n" +
      "Print the MoonPRQL CLI version.\n\n" +
      "Options:\n" +
      "      --error-format <text|json> Diagnostic output format on stderr (default: text)\n" +
      "  -h, --help                     Show this help message\n"
    Some("help") =>
      "Usage: moonprql help [SUBCOMMAND]\n\n" +
      "Show general or subcommand-specific usage help.\n"
    _ =>
      "moonprql " +
      @moonprql.version() +
      " - Pure MoonBit PRQL compiler, lineage analyzer, and formatter\n\n" +
      "Usage: moonprql <SUBCOMMAND> [OPTIONS]\n\n" +
      "Subcommands:\n" +
      "  compile    Compile PRQL into SQL\n" +
      "  plan       Inspect Anchor-split SQL CTE plan\n" +
      "  parse      Parse PRQL into PL AST\n" +
      "  resolve    Resolve PRQL into RQ IR\n" +
      "  lineage    Analyze output column lineage\n" +
      "  fmt        Format PRQL source files\n" +
      "  targets    List supported SQL target dialects\n" +
      "  version    Print version information\n" +
      "  help       Show help for a subcommand\n\n" +
      "Global Options:\n" +
      "      --error-format <text|json> Diagnostic output format on stderr (default: text)\n" +
      "  -h, --help                     Show help message\n" +
      "  -V, --version                  Print version information\n"
  }
}

///|
fn run_compile(
  cmd : CompileCommand,
  schema : @semantic.SchemaCatalog?,
  settings : CompilerSettings,
  ef : ErrorFormat,
  io : CliIo,
) -> Int32 {
  let max_bytes = settings.limits.parse.max_source_bytes
  let loaded = match read_input(io, cmd.input, max_bytes) {
    Ok(v) => v
    Err(err) => {
      ignore(
        emit_stderr(io, format_io_error(cmd.input.display_path(), err, ef)),
      )
      return EXIT_ERROR
    }
  }
  let options : @sql.CompileOptions = {
    target: cmd.target,
    format: !cmd.compact,
    signature_comment: !cmd.no_signature,
    limits: settings.limits,
  }
  let result = match schema {
    Some(cat) =>
      @moonprql.compile_with_schema_and_policy(
        loaded.source,
        options,
        settings.semantic_policy,
        settings.sql_policy,
        cat,
        open_output_policy=settings.open_output_policy,
      )
    None =>
      @moonprql.compile_with_policy(
        loaded.source,
        options,
        settings.semantic_policy,
        settings.sql_policy,
        open_output_policy=settings.open_output_policy,
      )
  }
  match result {
    Ok(sql) => {
      let out = ensure_trailing_lf(sql)
      match cmd.output {
        None =>
          match emit_stdout(io, out, ef) {
            Some(code) => code
            None => EXIT_OK
          }
        Some(path) =>
          match (io.write_file)(path, out, None) {
            Ok(_) => EXIT_OK
            Err(err) => {
              ignore(emit_stderr(io, format_io_error(path, err, ef)))
              EXIT_ERROR
            }
          }
      }
    }
    Err(err) => {
      let msg = format_rendered_error(
        cmd.input,
        err.code_str(),
        err.message(),
        err.span(),
        err.hint(),
        err.render(loaded.source),
        ef,
      )
      ignore(emit_stderr(io, msg))
      EXIT_ERROR
    }
  }
}

///|
fn run_plan(
  cmd : PlanCommand,
  schema : @semantic.SchemaCatalog?,
  settings : CompilerSettings,
  ef : ErrorFormat,
  io : CliIo,
) -> Int32 {
  let max_bytes = settings.limits.parse.max_source_bytes
  let loaded = match read_input(io, cmd.input, max_bytes) {
    Ok(v) => v
    Err(err) => {
      ignore(
        emit_stderr(io, format_io_error(cmd.input.display_path(), err, ef)),
      )
      return EXIT_ERROR
    }
  }
  let options : @sql.CompileOptions = {
    target: cmd.target,
    format: !cmd.compact,
    signature_comment: !cmd.no_signature,
    limits: settings.limits,
  }
  let result = match schema {
    Some(cat) =>
      @moonprql.inspect_sql_plan_with_schema_and_policy(
        loaded.source,
        options,
        settings.semantic_policy,
        settings.sql_policy,
        cat,
        open_output_policy=settings.open_output_policy,
      )
    None =>
      @moonprql.inspect_sql_plan_with_policy(
        loaded.source,
        options,
        settings.semantic_policy,
        settings.sql_policy,
        open_output_policy=settings.open_output_policy,
      )
  }
  match result {
    Ok(plan) => {
      let out = if cmd.json {
        ensure_trailing_lf(plan.to_json())
      } else {
        render_plan_summary(plan)
      }
      match emit_stdout(io, out, ef) {
        Some(code) => code
        None => EXIT_OK
      }
    }
    Err(err) => {
      let msg = format_rendered_error(
        cmd.input,
        err.code_str(),
        err.message(),
        err.span(),
        err.hint(),
        err.render(loaded.source),
        ef,
      )
      ignore(emit_stderr(io, msg))
      EXIT_ERROR
    }
  }
}

///|
fn run_parse(
  cmd : InspectCommand,
  settings : CompilerSettings,
  ef : ErrorFormat,
  io : CliIo,
) -> Int32 {
  let max_bytes = settings.limits.parse.max_source_bytes
  let loaded = match read_input(io, cmd.input, max_bytes) {
    Ok(v) => v
    Err(err) => {
      ignore(
        emit_stderr(io, format_io_error(cmd.input.display_path(), err, ef)),
      )
      return EXIT_ERROR
    }
  }
  match @moonprql.parse_with_limits(loaded.source, settings.limits.parse) {
    Ok(program) => {
      let out = if cmd.json {
        ensure_trailing_lf(program.to_json())
      } else {
        render_parse_summary(program)
      }
      match emit_stdout(io, out, ef) {
        Some(code) => code
        None => EXIT_OK
      }
    }
    Err(err) => {
      let msg = format_rendered_error(
        cmd.input,
        err.code.as_str(),
        err.message,
        err.span,
        err.hint,
        err.render(loaded.source),
        ef,
      )
      ignore(emit_stderr(io, msg))
      EXIT_ERROR
    }
  }
}

///|
fn run_resolve(
  cmd : InspectCommand,
  schema : @semantic.SchemaCatalog?,
  settings : CompilerSettings,
  ef : ErrorFormat,
  io : CliIo,
) -> Int32 {
  let max_bytes = settings.limits.parse.max_source_bytes
  let loaded = match read_input(io, cmd.input, max_bytes) {
    Ok(v) => v
    Err(err) => {
      ignore(
        emit_stderr(io, format_io_error(cmd.input.display_path(), err, ef)),
      )
      return EXIT_ERROR
    }
  }
  let resolve_opts : @semantic.ResolveOptions = {
    limits: settings.limits,
    policy: settings.semantic_policy,
  }
  let result = match schema {
    Some(cat) =>
      @moonprql.resolve_with_schema_and_options(
        loaded.source,
        resolve_opts,
        cat,
      )
    None => @moonprql.resolve_with_options(loaded.source, resolve_opts)
  }
  match result {
    Ok(query) => {
      let out = if cmd.json {
        ensure_trailing_lf(query.to_json())
      } else {
        render_resolve_summary(query)
      }
      match emit_stdout(io, out, ef) {
        Some(code) => code
        None => EXIT_OK
      }
    }
    Err(err) => {
      let msg = format_rendered_error(
        cmd.input,
        err.code.as_str(),
        err.message,
        err.span,
        err.hint,
        err.render(loaded.source),
        ef,
      )
      ignore(emit_stderr(io, msg))
      EXIT_ERROR
    }
  }
}

///|
fn run_lineage(
  cmd : InspectCommand,
  schema : @semantic.SchemaCatalog?,
  settings : CompilerSettings,
  ef : ErrorFormat,
  io : CliIo,
) -> Int32 {
  let max_bytes = settings.limits.parse.max_source_bytes
  let loaded = match read_input(io, cmd.input, max_bytes) {
    Ok(v) => v
    Err(err) => {
      ignore(
        emit_stderr(io, format_io_error(cmd.input.display_path(), err, ef)),
      )
      return EXIT_ERROR
    }
  }
  let resolve_opts : @semantic.ResolveOptions = {
    limits: settings.limits,
    policy: settings.semantic_policy,
  }
  let result = match schema {
    Some(cat) =>
      @moonprql.lineage_with_schema_and_options(
        loaded.source,
        resolve_opts,
        cat,
      )
    None => @moonprql.lineage_with_options(loaded.source, resolve_opts)
  }
  match result {
    Ok(lin) => {
      let out = if cmd.json {
        ensure_trailing_lf(lin.to_json())
      } else {
        render_lineage_summary(lin)
      }
      match emit_stdout(io, out, ef) {
        Some(code) => code
        None => EXIT_OK
      }
    }
    Err(err) => {
      let msg = format_rendered_error(
        cmd.input,
        err.code.as_str(),
        err.message,
        err.span,
        err.hint,
        err.render(loaded.source),
        ef,
      )
      ignore(emit_stderr(io, msg))
      EXIT_ERROR
    }
  }
}

///|
fn run_lineage_detailed(
  cmd : DetailedLineageCommand,
  schema : @semantic.SchemaCatalog?,
  settings : CompilerSettings,
  ef : ErrorFormat,
  io : CliIo,
) -> Int32 {
  let max_bytes = settings.limits.parse.max_source_bytes
  let loaded = match read_input(io, cmd.input, max_bytes) {
    Ok(v) => v
    Err(err) => {
      ignore(
        emit_stderr(io, format_io_error(cmd.input.display_path(), err, ef)),
      )
      return EXIT_ERROR
    }
  }
  let resolve_opts : @semantic.ResolveOptions = {
    limits: settings.limits,
    policy: settings.semantic_policy,
  }
  let result = match schema {
    Some(cat) =>
      @moonprql.lineage_detailed_with_schema_and_options(
        loaded.source,
        resolve_opts,
        cat,
      )
    None => @moonprql.lineage_detailed_with_options(loaded.source, resolve_opts)
  }
  match result {
    Ok(det) => {
      let out = if cmd.json {
        ensure_trailing_lf(det.to_json())
      } else {
        render_detailed_lineage_summary(det)
      }
      match emit_stdout(io, out, ef) {
        Some(code) => code
        None => EXIT_OK
      }
    }
    Err(err) => {
      let msg = format_rendered_error(
        cmd.input,
        err.code.as_str(),
        err.message,
        err.span,
        err.hint,
        err.render(loaded.source),
        ef,
      )
      ignore(emit_stderr(io, msg))
      EXIT_ERROR
    }
  }
}

///|
fn run_fmt(
  cmd : FmtCommand,
  settings : CompilerSettings,
  ef : ErrorFormat,
  io : CliIo,
) -> Int32 {
  let max_bytes = settings.limits.parse.max_source_bytes
  let parse_limits = settings.limits.parse
  match cmd.mode {
    Stdout => {
      let input = cmd.inputs[0]
      let loaded = match read_input(io, input, max_bytes) {
        Ok(v) => v
        Err(err) => {
          ignore(
            emit_stderr(io, format_io_error(input.display_path(), err, ef)),
          )
          return EXIT_ERROR
        }
      }
      match format_canonical(input, loaded.source, parse_limits, ef) {
        Ok(formatted) =>
          match emit_stdout(io, formatted, ef) {
            Some(code) => code
            None => EXIT_OK
          }
        Err(msg) => {
          ignore(emit_stderr(io, msg))
          EXIT_ERROR
        }
      }
    }
    Check => {
      let mut had_error = false
      for input in cmd.inputs {
        let loaded = match read_input(io, input, max_bytes) {
          Ok(v) => v
          Err(err) => {
            had_error = true
            if !emit_stderr(io, format_io_error(input.display_path(), err, ef)) {
              return EXIT_ERROR
            }
            continue
          }
        }
        match format_canonical(input, loaded.source, parse_limits, ef) {
          Ok(formatted) =>
            if formatted != loaded.original {
              had_error = true
              if !emit_stderr(io, format_needs_formatting_error(input, ef)) {
                return EXIT_ERROR
              }
            }
          Err(msg) => {
            had_error = true
            if !emit_stderr(io, msg) {
              return EXIT_ERROR
            }
          }
        }
      }
      if had_error {
        EXIT_ERROR
      } else {
        EXIT_OK
      }
    }
    Write => {
      let mut had_error = false
      for input in cmd.inputs {
        let path = match input {
          File(p) => p
          Stdin => {
            had_error = true
            if !emit_stderr(
                io,
                format_io_error(
                  "<stdin>",
                  IoFailure("cannot write formatted output to stdin"),
                  ef,
                ),
              ) {
              return EXIT_ERROR
            }
            continue
          }
        }
        let loaded = match read_input(io, input, max_bytes) {
          Ok(v) => v
          Err(err) => {
            had_error = true
            if !emit_stderr(io, format_io_error(path, err, ef)) {
              return EXIT_ERROR
            }
            continue
          }
        }
        match format_canonical(input, loaded.source, parse_limits, ef) {
          Ok(formatted) =>
            if formatted != loaded.original {
              let expected_version = match loaded.version {
                Some(v) if !v.is_empty() => Some(v)
                _ => {
                  had_error = true
                  if !emit_stderr(
                      io,
                      format_io_error(
                        path,
                        Conflict(
                          "cannot safely rewrite file in place without a file identity/version token",
                        ),
                        ef,
                      ),
                    ) {
                    return EXIT_ERROR
                  }
                  continue
                }
              }
              match (io.write_file)(path, formatted, expected_version) {
                Ok(_) => ()
                Err(err) => {
                  had_error = true
                  if !emit_stderr(io, format_io_error(path, err, ef)) {
                    return EXIT_ERROR
                  }
                }
              }
            }
          Err(msg) => {
            had_error = true
            if !emit_stderr(io, msg) {
              return EXIT_ERROR
            }
          }
        }
      }
      if had_error {
        EXIT_ERROR
      } else {
        EXIT_OK
      }
    }
  }
}

///|
fn run_targets(json : Bool, ef : ErrorFormat, io : CliIo) -> Int32 {
  let targets = @moonprql.sql_targets()
  let out = if json {
    render_targets_json(targets)
  } else {
    let sb = StringBuilder()
    for t in targets {
      sb.write_string(t)
      sb.write_char('\n')
    }
    sb.to_string()
  }
  match emit_stdout(io, out, ef) {
    Some(code) => code
    None => EXIT_OK
  }
}

///|
/// Execute the MoonPRQL CLI against an argument vector (without `argv[0]`)
/// and host-supplied `CliIo` callbacks, returning the process exit code (`0`/`1`/`2`).
pub fn run(args : Array[String], io : CliIo) -> Int32 {
  let parsed = match parse_extended_args_with_schema(args) {
    Ok(p) => p
    Err(err) =>
      if emit_stderr(io, format_arg_error(err)) {
        return EXIT_USAGE
      } else {
        return EXIT_ERROR
      }
  }
  let ef = parsed.error_format
  let settings = parsed.settings
  let schema = parsed.schema
  match parsed.command {
    Legacy(Compile(cmd)) => run_compile(cmd, schema, settings, ef, io)
    Plan(cmd) => run_plan(cmd, schema, settings, ef, io)
    Legacy(Parse(cmd)) => run_parse(cmd, settings, ef, io)
    Legacy(Resolve(cmd)) => run_resolve(cmd, schema, settings, ef, io)
    Legacy(Lineage(cmd)) => run_lineage(cmd, schema, settings, ef, io)
    LineageDetailed(cmd) => run_lineage_detailed(cmd, schema, settings, ef, io)
    Legacy(Fmt(cmd)) => run_fmt(cmd, settings, ef, io)
    Legacy(Targets(json)) => run_targets(json, ef, io)
    Legacy(Version) =>
      match emit_stdout(io, "moonprql " + @moonprql.version() + "\n", ef) {
        Some(code) => code
        None => EXIT_OK
      }
    Legacy(Help(topic)) =>
      match emit_stdout(io, render_help(topic), ef) {
        Some(code) => code
        None => EXIT_OK
      }
  }
}
