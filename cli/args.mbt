///|
const CLI_HARD_MAX_TOKENS : Int32 = 10000000

///|
const CLI_HARD_MAX_AST_NODES : Int32 = 10000000

///|
const CLI_HARD_MAX_PARSE_DEPTH : Int32 = 512

///|
const CLI_HARD_MAX_CALL_DEPTH : Int32 = 256

///|
const CLI_HARD_MAX_EXPANSION_STEPS : Int32 = 100000

///|
const CLI_HARD_MAX_CTE_COUNT : Int32 = 256

///|
const CLI_HARD_MAX_OUTPUT_BYTES : Int32 = 16777216

///|
fn strip_ascii_prefix(s : String, prefix : String) -> String? {
  if !s.has_prefix(prefix) {
    return None
  }
  let sb = StringBuilder()
  let mut skip = prefix.length()
  for ch in s {
    if skip > 0 {
      skip -= 1
    } else {
      sb.write_char(ch)
    }
  }
  Some(sb.to_string())
}

///|
fn parse_error_format_value(raw : String) -> ErrorFormat? {
  match raw {
    "text" => Some(Text)
    "json" => Some(Json)
    _ => None
  }
}

///|
fn parse_sqlite_profile_value(raw : String) -> @sql.SqliteProfile? {
  match raw {
    "minimal" => Some(Minimal)
    "math" => Some(MathExtensions)
    "math-regexp" => Some(MathAndRegexp)
    _ => None
  }
}

///|
fn parse_intersect_mode_value(raw : String) -> @sql.IntersectMode? {
  match raw {
    "upstream" => Some(Upstream)
    "bag-all" => Some(BagAll)
    _ => None
  }
}

///|
fn is_known_subcommand(s : String) -> Bool {
  match s {
    "compile"
    | "plan"
    | "parse"
    | "resolve"
    | "lineage"
    | "fmt"
    | "targets"
    | "version"
    | "help" => true
    _ => false
  }
}

///|
/// Unified separated-option value rule shared by both the error-format pre-scan
/// (including native raw-argv validation) and the main parser:
/// bare `"--"` is NEVER swallowed as the value of a separated option.
fn next_separated_value(args : Array[String], index : Int32) -> String? {
  if index + 1 >= args.length() {
    return None
  }
  let next = args[index + 1]
  if next == "--" {
    None
  } else {
    Some(next)
  }
}

///|
fn next_separated_opt_present(args : Array[String?], index : Int32) -> Bool {
  if index + 1 >= args.length() {
    return false
  }
  match args[index + 1] {
    Some("--") => false
    _ => true
  }
}

///|
fn takes_separated_value_for_subcommand(
  subcommand : String,
  arg : String,
) -> Bool {
  match arg {
    "-t" | "--target" => subcommand == "compile" || subcommand == "plan"
    "-o" | "--output" => subcommand == "compile"
    "--schema-json" =>
      subcommand == "compile" ||
      subcommand == "plan" ||
      subcommand == "resolve" ||
      subcommand == "lineage"
    "--sqlite-profile"
    | "--intersect-mode"
    | "--max-cte-count"
    | "--max-output-bytes" => subcommand == "compile" || subcommand == "plan"
    "--max-call-depth" | "--max-expansion-steps" =>
      subcommand == "compile" ||
      subcommand == "plan" ||
      subcommand == "resolve" ||
      subcommand == "lineage"
    "--max-source-bytes"
    | "--max-tokens"
    | "--max-ast-nodes"
    | "--max-parse-depth" =>
      subcommand == "compile" ||
      subcommand == "plan" ||
      subcommand == "parse" ||
      subcommand == "resolve" ||
      subcommand == "lineage" ||
      subcommand == "fmt"
    _ => false
  }
}

///|
fn find_subcommand_name_opt(args : Array[String?]) -> String {
  let mut i = 0
  let n = args.length()
  while i < n {
    match args[i] {
      None => return ""
      Some(arg) => {
        if arg == "--" {
          return ""
        }
        if arg == "--error-format" {
          if next_separated_opt_present(args, i) {
            i += 2
          } else {
            i += 1
          }
          continue
        }
        if arg.has_prefix("--error-format=") {
          i += 1
          continue
        }
        if arg == "-h" || arg == "--help" || arg == "-V" || arg == "--version" {
          return ""
        }
        if arg.has_prefix("-") {
          return ""
        }
        return arg
      }
    }
  }
  ""
}

///|
/// Detect the effective `--error-format` appearing before bare `--`, honoring
/// the exact same separated option-value rules as `parse_extended_args`:
/// - `None` entries represent undecodable raw OS arguments (skipped without aborting);
/// - values consumed by value-taking flags on their applicable subcommands are skipped;
/// - bare `--` is never swallowed by an option and terminates scanning immediately.
pub fn detect_error_format(args : Array[String?]) -> ErrorFormat {
  let subcommand = find_subcommand_name_opt(args)
  let mut ef : ErrorFormat = Text
  let mut i = 0
  let n = args.length()
  let mut saw_subcommand = false
  while i < n {
    match args[i] {
      None => {
        i += 1
        continue
      }
      Some(arg) => {
        if arg == "--" {
          break
        }
        if !saw_subcommand && is_known_subcommand(arg) {
          saw_subcommand = true
          i += 1
          continue
        }
        if saw_subcommand &&
          takes_separated_value_for_subcommand(subcommand, arg) {
          if next_separated_opt_present(args, i) {
            i += 2
          } else {
            i += 1
          }
          continue
        }
        if arg == "--error-format" {
          if next_separated_opt_present(args, i) {
            match args[i + 1] {
              Some(val) =>
                match parse_error_format_value(val) {
                  Some(parsed) => ef = parsed
                  None => ()
                }
              None => ()
            }
            i += 2
          } else {
            i += 1
          }
          continue
        }
        match strip_ascii_prefix(arg, "--error-format=") {
          Some(val) => {
            match parse_error_format_value(val) {
              Some(parsed) => ef = parsed
              None => ()
            }
            i += 1
            continue
          }
          None => ()
        }
        i += 1
      }
    }
  }
  ef
}

///|
/// Internal parse result carrying the schema catalog alongside the legacy
/// extended command record.
priv struct ParsedRun {
  command : ExtendedCommand
  settings : CompilerSettings
  error_format : ErrorFormat
  schema : @semantic.SchemaCatalog?
}

///|
fn make_ext_arg_err(
  message : String,
  hint : String?,
  error_format : ErrorFormat,
) -> Result[ParsedRun, ArgError] {
  Err({ message, hint, error_format, })
}

///|
fn empty_input_path_err(
  fallback_ef : ErrorFormat,
) -> Result[ParsedRun, ArgError] {
  make_ext_arg_err(
    "input file path cannot be empty",
    Some("provide a non-empty file path or `-` for stdin"),
    fallback_ef,
  )
}

///|
fn parse_positive_int32_in_range(
  flag : String,
  raw : String,
  min_val : Int32,
  max_val : Int32,
  hint : String,
  fallback_ef : ErrorFormat,
) -> Result[Int32, ArgError] {
  if raw.is_empty() {
    return Err({
      message: "invalid value `\{raw}` for `\{flag}`: expected integer in \{min_val}..\{max_val}",
      hint: Some(hint),
      error_format: fallback_ef,
    })
  }
  let mut acc : Int64 = 0
  let max64 = max_val.to_int64()
  for ch in raw {
    let code = ch.to_int()
    if code < 48 || code > 57 {
      return Err({
        message: "invalid value `\{raw}` for `\{flag}`: expected positive integer in \{min_val}..\{max_val}",
        hint: Some(hint),
        error_format: fallback_ef,
      })
    }
    acc = acc * 10L + (code - 48).to_int64()
    if acc > max64 {
      return Err({
        message: "value `\{raw}` for `\{flag}` exceeds maximum allowed limit \{max_val}",
        hint: Some(hint),
        error_format: fallback_ef,
      })
    }
  }
  let v = acc.to_int()
  if v < min_val || v > max_val {
    return Err({
      message: "value `\{raw}` for `\{flag}` must be in \{min_val}..\{max_val}",
      hint: Some(hint),
      error_format: fallback_ef,
    })
  }
  Ok(v)
}

///|
priv enum SettingConsumption {
  NotMatched
  Consumed(Int32, CompilerSettings)
  Failed(ArgError)
}

///|
fn extract_flag_value(
  args : Array[String],
  index : Int32,
  flag : String,
  hint : String,
  fallback_ef : ErrorFormat,
) -> Result[(String, Int32)?, ArgError] {
  let arg = args[index]
  if arg == flag {
    match next_separated_value(args, index) {
      Some(v) => Ok(Some((v, index + 2)))
      None =>
        Err({
          message: "missing value for `\{flag}`",
          hint: Some(hint),
          error_format: fallback_ef,
        })
    }
  } else {
    match strip_ascii_prefix(arg, flag + "=") {
      Some(v) => Ok(Some((v, index + 1)))
      None => Ok(None)
    }
  }
}

///|
fn flag_inapplicable_err(
  flag : String,
  subcommand : String,
  applicable_to : String,
  fallback_ef : ErrorFormat,
) -> SettingConsumption {
  Failed({
    message: "option `\{flag}` is not applicable to `\{subcommand}`",
    hint: Some("`\{flag}` is only supported by: \{applicable_to}"),
    error_format: fallback_ef,
  })
}

///|
fn try_consume_compiler_setting(
  subcommand : String,
  allow_parse_limits : Bool,
  allow_semantic : Bool,
  allow_sql : Bool,
  args : Array[String],
  i : Int32,
  settings : CompilerSettings,
  fallback_ef : ErrorFormat,
) -> SettingConsumption {
  let arg = args[i]

  // --- Boolean SemanticPolicy flags ---
  if arg == "--strict-duplicate-aliases" {
    if !allow_semantic {
      return flag_inapplicable_err(
        arg, subcommand, "compile, plan, resolve, lineage", fallback_ef,
      )
    }
    return Consumed(i + 1, {
      ..settings,
      semantic_policy: {
        ..settings.semantic_policy,
        strict_duplicate_aliases: true,
      },
    })
  }
  if arg == "--strict-return-types" {
    if !allow_semantic {
      return flag_inapplicable_err(
        arg, subcommand, "compile, plan, resolve, lineage", fallback_ef,
      )
    }
    return Consumed(i + 1, {
      ..settings,
      semantic_policy: {
        ..settings.semantic_policy,
        strict_return_types: true,
      },
    })
  }
  if arg == "--first-last-explicit-frames" {
    if !allow_semantic {
      return flag_inapplicable_err(
        arg, subcommand, "compile, plan, resolve, lineage", fallback_ef,
      )
    }
    return Consumed(i + 1, {
      ..settings,
      semantic_policy: {
        ..settings.semantic_policy,
        first_last_explicit_frames: true,
      },
    })
  }

  // --- Boolean OpenOutputPolicy flag (Batch 1D R2) ---
  if arg == "--strict-open-outputs" {
    if !allow_sql {
      return flag_inapplicable_err(
        arg, subcommand, "compile, plan", fallback_ef,
      )
    }
    return Consumed(i + 1, {
      ..settings,
      open_output_policy: { strict_open_outputs: true, },
    })
  }

  // --- Boolean SqlPolicy flag ---
  if arg == "--reject-format-specifiers" {
    if !allow_sql {
      return flag_inapplicable_err(
        arg, subcommand, "compile, plan", fallback_ef,
      )
    }
    return Consumed(i + 1, {
      ..settings,
      sql_policy: { ..settings.sql_policy, reject_format_specifiers: true, },
    })
  }

  // --- Value-taking SqlPolicy flags ---
  if arg == "--sqlite-profile" || arg.has_prefix("--sqlite-profile=") {
    if !allow_sql {
      return flag_inapplicable_err(
        "--sqlite-profile", subcommand, "compile, plan", fallback_ef,
      )
    }
    match
      extract_flag_value(
        args, i, "--sqlite-profile", "expected `minimal`, `math`, or `math-regexp`",
        fallback_ef,
      ) {
      Err(e) => return Failed(e)
      Ok(Some((raw, next_i))) =>
        match parse_sqlite_profile_value(raw) {
          Some(prof) =>
            return Consumed(next_i, {
              ..settings,
              sql_policy: { ..settings.sql_policy, sqlite_profile: prof, },
            })
          None =>
            return Failed({
              message: "invalid value `\{raw}` for `--sqlite-profile`",
              hint: Some("expected `minimal`, `math`, or `math-regexp`"),
              error_format: fallback_ef,
            })
        }
      Ok(None) => ()
    }
  }
  if arg == "--intersect-mode" || arg.has_prefix("--intersect-mode=") {
    if !allow_sql {
      return flag_inapplicable_err(
        "--intersect-mode", subcommand, "compile, plan", fallback_ef,
      )
    }
    match
      extract_flag_value(
        args, i, "--intersect-mode", "expected `upstream` or `bag-all`", fallback_ef,
      ) {
      Err(e) => return Failed(e)
      Ok(Some((raw, next_i))) =>
        match parse_intersect_mode_value(raw) {
          Some(mode) =>
            return Consumed(next_i, {
              ..settings,
              sql_policy: { ..settings.sql_policy, intersect_mode: mode, },
            })
          None =>
            return Failed({
              message: "invalid value `\{raw}` for `--intersect-mode`",
              hint: Some("expected `upstream` or `bag-all`"),
              error_format: fallback_ef,
            })
        }
      Ok(None) => ()
    }
  }

  // --- ParseLimits flags (1..CLI_HARD_MAX_SOURCE_BYTES etc.) ---
  if arg == "--max-source-bytes" || arg.has_prefix("--max-source-bytes=") {
    if !allow_parse_limits {
      return flag_inapplicable_err(
        "--max-source-bytes", subcommand, "compile, plan, parse, resolve, lineage, fmt",
        fallback_ef,
      )
    }
    let hint = "native CLI `--max-source-bytes` must be in 1..1048576 (1 MiB write-back verification ceiling)"
    match extract_flag_value(args, i, "--max-source-bytes", hint, fallback_ef) {
      Err(e) => return Failed(e)
      Ok(Some((raw, next_i))) =>
        match
          parse_positive_int32_in_range(
            "--max-source-bytes",
            raw,
            1,
            CLI_HARD_MAX_SOURCE_BYTES,
            hint,
            fallback_ef,
          ) {
          Err(e) => return Failed(e)
          Ok(v) =>
            return Consumed(next_i, {
              ..settings,
              limits: {
                ..settings.limits,
                parse: { ..settings.limits.parse, max_source_bytes: v, },
              },
            })
        }
      Ok(None) => ()
    }
  }
  if arg == "--max-tokens" || arg.has_prefix("--max-tokens=") {
    if !allow_parse_limits {
      return flag_inapplicable_err(
        "--max-tokens", subcommand, "compile, plan, parse, resolve, lineage, fmt",
        fallback_ef,
      )
    }
    let hint = "provide a positive integer in 1..10000000"
    match extract_flag_value(args, i, "--max-tokens", hint, fallback_ef) {
      Err(e) => return Failed(e)
      Ok(Some((raw, next_i))) =>
        match
          parse_positive_int32_in_range(
            "--max-tokens",
            raw,
            1,
            CLI_HARD_MAX_TOKENS,
            hint,
            fallback_ef,
          ) {
          Err(e) => return Failed(e)
          Ok(v) =>
            return Consumed(next_i, {
              ..settings,
              limits: {
                ..settings.limits,
                parse: { ..settings.limits.parse, max_tokens: v, },
              },
            })
        }
      Ok(None) => ()
    }
  }
  if arg == "--max-ast-nodes" || arg.has_prefix("--max-ast-nodes=") {
    if !allow_parse_limits {
      return flag_inapplicable_err(
        "--max-ast-nodes", subcommand, "compile, plan, parse, resolve, lineage, fmt",
        fallback_ef,
      )
    }
    let hint = "provide a positive integer in 1..10000000"
    match extract_flag_value(args, i, "--max-ast-nodes", hint, fallback_ef) {
      Err(e) => return Failed(e)
      Ok(Some((raw, next_i))) =>
        match
          parse_positive_int32_in_range(
            "--max-ast-nodes",
            raw,
            1,
            CLI_HARD_MAX_AST_NODES,
            hint,
            fallback_ef,
          ) {
          Err(e) => return Failed(e)
          Ok(v) =>
            return Consumed(next_i, {
              ..settings,
              limits: {
                ..settings.limits,
                parse: { ..settings.limits.parse, max_ast_nodes: v, },
              },
            })
        }
      Ok(None) => ()
    }
  }
  if arg == "--max-parse-depth" || arg.has_prefix("--max-parse-depth=") {
    if !allow_parse_limits {
      return flag_inapplicable_err(
        "--max-parse-depth", subcommand, "compile, plan, parse, resolve, lineage, fmt",
        fallback_ef,
      )
    }
    let hint = "provide a positive integer in 1..512"
    match extract_flag_value(args, i, "--max-parse-depth", hint, fallback_ef) {
      Err(e) => return Failed(e)
      Ok(Some((raw, next_i))) =>
        match
          parse_positive_int32_in_range(
            "--max-parse-depth",
            raw,
            1,
            CLI_HARD_MAX_PARSE_DEPTH,
            hint,
            fallback_ef,
          ) {
          Err(e) => return Failed(e)
          Ok(v) =>
            return Consumed(next_i, {
              ..settings,
              limits: {
                ..settings.limits,
                parse: { ..settings.limits.parse, max_parse_depth: v, },
              },
            })
        }
      Ok(None) => ()
    }
  }

  // --- Semantic CompileLimits flags ---
  if arg == "--max-call-depth" || arg.has_prefix("--max-call-depth=") {
    if !allow_semantic {
      return flag_inapplicable_err(
        "--max-call-depth", subcommand, "compile, plan, resolve, lineage", fallback_ef,
      )
    }
    let hint = "provide a positive integer in 1..256"
    match extract_flag_value(args, i, "--max-call-depth", hint, fallback_ef) {
      Err(e) => return Failed(e)
      Ok(Some((raw, next_i))) =>
        match
          parse_positive_int32_in_range(
            "--max-call-depth",
            raw,
            1,
            CLI_HARD_MAX_CALL_DEPTH,
            hint,
            fallback_ef,
          ) {
          Err(e) => return Failed(e)
          Ok(v) =>
            return Consumed(next_i, {
              ..settings,
              limits: { ..settings.limits, max_call_depth: v, },
            })
        }
      Ok(None) => ()
    }
  }
  if arg == "--max-expansion-steps" || arg.has_prefix("--max-expansion-steps=") {
    if !allow_semantic {
      return flag_inapplicable_err(
        "--max-expansion-steps", subcommand, "compile, plan, resolve, lineage", fallback_ef,
      )
    }
    let hint = "provide a positive integer in 1..100000"
    match
      extract_flag_value(args, i, "--max-expansion-steps", hint, fallback_ef) {
      Err(e) => return Failed(e)
      Ok(Some((raw, next_i))) =>
        match
          parse_positive_int32_in_range(
            "--max-expansion-steps",
            raw,
            1,
            CLI_HARD_MAX_EXPANSION_STEPS,
            hint,
            fallback_ef,
          ) {
          Err(e) => return Failed(e)
          Ok(v) =>
            return Consumed(next_i, {
              ..settings,
              limits: { ..settings.limits, max_expansion_steps: v, },
            })
        }
      Ok(None) => ()
    }
  }

  // --- SQL CompileLimits flags ---
  if arg == "--max-cte-count" || arg.has_prefix("--max-cte-count=") {
    if !allow_sql {
      return flag_inapplicable_err(
        "--max-cte-count", subcommand, "compile, plan", fallback_ef,
      )
    }
    let hint = "provide a positive integer in 1..256"
    match extract_flag_value(args, i, "--max-cte-count", hint, fallback_ef) {
      Err(e) => return Failed(e)
      Ok(Some((raw, next_i))) =>
        match
          parse_positive_int32_in_range(
            "--max-cte-count",
            raw,
            1,
            CLI_HARD_MAX_CTE_COUNT,
            hint,
            fallback_ef,
          ) {
          Err(e) => return Failed(e)
          Ok(v) =>
            return Consumed(next_i, {
              ..settings,
              limits: { ..settings.limits, max_cte_count: v, },
            })
        }
      Ok(None) => ()
    }
  }
  if arg == "--max-output-bytes" || arg.has_prefix("--max-output-bytes=") {
    if !allow_sql {
      return flag_inapplicable_err(
        "--max-output-bytes", subcommand, "compile, plan", fallback_ef,
      )
    }
    let hint = "provide a positive integer in 1..16777216"
    match extract_flag_value(args, i, "--max-output-bytes", hint, fallback_ef) {
      Err(e) => return Failed(e)
      Ok(Some((raw, next_i))) =>
        match
          parse_positive_int32_in_range(
            "--max-output-bytes",
            raw,
            1,
            CLI_HARD_MAX_OUTPUT_BYTES,
            hint,
            fallback_ef,
          ) {
          Err(e) => return Failed(e)
          Ok(v) =>
            return Consumed(next_i, {
              ..settings,
              limits: { ..settings.limits, max_output_bytes: v, },
            })
        }
      Ok(None) => ()
    }
  }

  NotMatched
}

///|
/// Result of attempting to consume `--schema-json <JSON>` / `--schema-json=<JSON>`.
priv enum SchemaOptionParse {
  SchemaOptionNotMatched
  SchemaOptionMatched(@semantic.SchemaCatalog, Int32)
  SchemaOptionFailed(ArgError)
}

///|
/// Consume `--schema-json` for commands that support compile-time schema input.
/// Duplicate occurrences and malformed/invalid schema documents are explicit
/// argument errors; commands that do not support schema reject the option.
fn try_consume_schema_json(
  args : Array[String],
  index : Int32,
  already_seen : Bool,
  fallback_ef : ErrorFormat,
) -> SchemaOptionParse {
  let arg = args[index]
  let (raw_opt, next_i) : (String?, Int32) = if arg == "--schema-json" {
    match next_separated_value(args, index) {
      Some(v) => (Some(v), index + 2)
      None =>
        return SchemaOptionFailed({
          message: "missing value for `--schema-json`",
          hint: Some(
            "expected a JSON schema document like {\"tables\":[{\"path\":[\"t\"],\"columns\":[\"id\"]}]}",
          ),
          error_format: fallback_ef,
        })
    }
  } else {
    match strip_ascii_prefix(arg, "--schema-json=") {
      Some(v) => (Some(v), index + 1)
      None => return SchemaOptionNotMatched
    }
  }
  if already_seen {
    return SchemaOptionFailed({
      message: "duplicate option `--schema-json`",
      hint: Some("pass `--schema-json` at most once"),
      error_format: fallback_ef,
    })
  }
  let raw = match raw_opt {
    Some(r) => r
    None => return SchemaOptionNotMatched
  }
  match @semantic.SchemaCatalog::from_json(raw) {
    Ok(catalog) => SchemaOptionMatched(catalog, next_i)
    Err(e) =>
      SchemaOptionFailed({
        message: "invalid `--schema-json` (\{e.code_str()}): \{e.message}",
        hint: Some(
          "expected a JSON schema document like {\"tables\":[{\"path\":[\"t\"],\"columns\":[\"id\",\"amount\"]}]}",
        ),
        error_format: fallback_ef,
      })
  }
}

///|
fn parse_compile_args(
  args : Array[String],
  start : Int32,
  initial_ef : ErrorFormat,
  fallback_ef : ErrorFormat,
) -> Result[ParsedRun, ArgError] {
  let mut target : @sql.Dialect? = None
  let mut compact = false
  let mut no_signature = false
  let mut output : String? = None
  let mut ef = initial_ef
  let mut settings = CompilerSettings::default()
  let mut saw_help = false
  let mut schema_catalog : @semantic.SchemaCatalog? = None
  let inputs : Array[InputSource] = []
  let mut after_double_dash = false
  let mut i = start
  let n = args.length()
  while i < n {
    let arg = args[i]
    if after_double_dash {
      if arg.is_empty() {
        return empty_input_path_err(fallback_ef)
      }
      inputs.push(File(arg))
      i += 1
      continue
    }
    if arg == "--" {
      after_double_dash = true
      i += 1
      continue
    }
    if arg == "-h" || arg == "--help" {
      saw_help = true
      i += 1
      continue
    }
    if arg == "--compact" {
      compact = true
      i += 1
      continue
    }
    if arg == "--no-signature" {
      no_signature = true
      i += 1
      continue
    }
    if arg == "-t" || arg == "--target" {
      let raw_target = match next_separated_value(args, i) {
        Some(v) => v
        None =>
          return make_ext_arg_err(
            "missing value for `\{arg}`",
            Some(
              "expected one of: sql.generic, sql.sqlite, sql.postgres, sql.mysql, sql.duckdb, sql.clickhouse, sql.bigquery, sql.ansi, sql.mssql, sql.snowflake, sql.redshift, sql.glaredb, sql.oracle, sql.any",
            ),
            fallback_ef,
          )
      }
      match @sql.parse_target_option(raw_target) {
        Ok(d) => target = d
        Err(e) => return make_ext_arg_err(e.message, e.hint, fallback_ef)
      }
      i += 2
      continue
    }
    match strip_ascii_prefix(arg, "--target=") {
      Some(raw_target) => {
        match @sql.parse_target_option(raw_target) {
          Ok(d) => target = d
          Err(e) => return make_ext_arg_err(e.message, e.hint, fallback_ef)
        }
        i += 1
        continue
      }
      None => ()
    }
    match strip_ascii_prefix(arg, "-t=") {
      Some(raw_target) => {
        match @sql.parse_target_option(raw_target) {
          Ok(d) => target = d
          Err(e) => return make_ext_arg_err(e.message, e.hint, fallback_ef)
        }
        i += 1
        continue
      }
      None => ()
    }
    if arg == "-o" || arg == "--output" {
      let out_path = match next_separated_value(args, i) {
        Some(v) => v
        None =>
          return make_ext_arg_err(
            "missing value for `\{arg}`",
            Some(
              "provide an output file path, `-` for stdout, or `\{arg}=--` for a literal file named `--`",
            ),
            fallback_ef,
          )
      }
      if out_path.is_empty() {
        return make_ext_arg_err(
          "output path for `\{arg}` cannot be empty",
          Some("provide a non-empty file path or `-` for stdout"),
          fallback_ef,
        )
      }
      output = if out_path == "-" { None } else { Some(out_path) }
      i += 2
      continue
    }
    match strip_ascii_prefix(arg, "--output=") {
      Some(out_path) => {
        if out_path.is_empty() {
          return make_ext_arg_err(
            "output path for `--output` cannot be empty",
            Some("provide a non-empty file path or `-` for stdout"),
            fallback_ef,
          )
        }
        output = if out_path == "-" { None } else { Some(out_path) }
        i += 1
        continue
      }
      None => ()
    }
    match strip_ascii_prefix(arg, "-o=") {
      Some(out_path) => {
        if out_path.is_empty() {
          return make_ext_arg_err(
            "output path for `-o` cannot be empty",
            Some("provide a non-empty file path or `-` for stdout"),
            fallback_ef,
          )
        }
        output = if out_path == "-" { None } else { Some(out_path) }
        i += 1
        continue
      }
      None => ()
    }
    if arg == "--error-format" {
      let raw_val = match next_separated_value(args, i) {
        Some(v) => v
        None =>
          return make_ext_arg_err(
            "missing value for `--error-format`",
            Some("expected `text` or `json`"),
            fallback_ef,
          )
      }
      match parse_error_format_value(raw_val) {
        Some(parsed) => ef = parsed
        None =>
          return make_ext_arg_err(
            "invalid value `\{raw_val}` for `--error-format`",
            Some("expected `text` or `json`"),
            fallback_ef,
          )
      }
      i += 2
      continue
    }
    match strip_ascii_prefix(arg, "--error-format=") {
      Some(val) => {
        match parse_error_format_value(val) {
          Some(parsed) => ef = parsed
          None =>
            return make_ext_arg_err(
              "invalid value `\{val}` for `--error-format`",
              Some("expected `text` or `json`"),
              fallback_ef,
            )
        }
        i += 1
        continue
      }
      None => ()
    }
    match
      try_consume_schema_json(args, i, schema_catalog is Some(_), fallback_ef) {
      SchemaOptionMatched(catalog, next_i) => {
        schema_catalog = Some(catalog)
        i = next_i
        continue
      }
      SchemaOptionFailed(e) => return Err(e)
      SchemaOptionNotMatched => ()
    }
    match
      try_consume_compiler_setting(
        "compile", true, true, true, args, i, settings, fallback_ef,
      ) {
      Consumed(next_i, new_settings) => {
        settings = new_settings
        i = next_i
        continue
      }
      Failed(e) => return Err(e)
      NotMatched => ()
    }
    if arg == "-" {
      inputs.push(Stdin)
      i += 1
      continue
    }
    if arg.has_prefix("-") {
      return make_ext_arg_err(
        "unknown option `\{arg}` for `compile`",
        Some("run `moonprql help compile` for usage"),
        fallback_ef,
      )
    }
    if arg.is_empty() {
      return empty_input_path_err(fallback_ef)
    }
    inputs.push(File(arg))
    i += 1
  }
  if saw_help {
    return Ok({
      command: Legacy(Help(Some("compile"))),
      settings: CompilerSettings::default(),
      error_format: ef,
      schema: None,
    })
  }
  if inputs.length() > 1 {
    return make_ext_arg_err(
      "`compile` accepts at most one input file, got \{inputs.length()}",
      Some("run `moonprql help compile` for usage"),
      fallback_ef,
    )
  }
  let input = if inputs.is_empty() { Stdin } else { inputs[0] }
  let compile_cmd : CompileCommand = {
    target,
    compact,
    no_signature,
    output,
    input,
  }
  Ok({
    command: Legacy(Compile(compile_cmd)),
    settings,
    error_format: ef,
    schema: schema_catalog,
  })
}

///|
fn parse_plan_args(
  args : Array[String],
  start : Int32,
  initial_ef : ErrorFormat,
  fallback_ef : ErrorFormat,
) -> Result[ParsedRun, ArgError] {
  let mut target : @sql.Dialect? = None
  let mut compact = false
  let mut no_signature = false
  let mut json = false
  let mut ef = initial_ef
  let mut settings = CompilerSettings::default()
  let mut saw_help = false
  let mut schema_catalog : @semantic.SchemaCatalog? = None
  let inputs : Array[InputSource] = []
  let mut after_double_dash = false
  let mut i = start
  let n = args.length()
  while i < n {
    let arg = args[i]
    if after_double_dash {
      if arg.is_empty() {
        return empty_input_path_err(fallback_ef)
      }
      inputs.push(File(arg))
      i += 1
      continue
    }
    if arg == "--" {
      after_double_dash = true
      i += 1
      continue
    }
    if arg == "-h" || arg == "--help" {
      saw_help = true
      i += 1
      continue
    }
    if arg == "--compact" {
      compact = true
      i += 1
      continue
    }
    if arg == "--no-signature" {
      no_signature = true
      i += 1
      continue
    }
    if arg == "--json" {
      json = true
      i += 1
      continue
    }
    if arg == "-t" || arg == "--target" {
      let raw_target = match next_separated_value(args, i) {
        Some(v) => v
        None =>
          return make_ext_arg_err(
            "missing value for `\{arg}`",
            Some(
              "expected one of: sql.generic, sql.sqlite, sql.postgres, sql.mysql, sql.duckdb, sql.clickhouse, sql.bigquery, sql.ansi, sql.mssql, sql.snowflake, sql.redshift, sql.glaredb, sql.oracle, sql.any",
            ),
            fallback_ef,
          )
      }
      match @sql.parse_target_option(raw_target) {
        Ok(d) => target = d
        Err(e) => return make_ext_arg_err(e.message, e.hint, fallback_ef)
      }
      i += 2
      continue
    }
    match strip_ascii_prefix(arg, "--target=") {
      Some(raw_target) => {
        match @sql.parse_target_option(raw_target) {
          Ok(d) => target = d
          Err(e) => return make_ext_arg_err(e.message, e.hint, fallback_ef)
        }
        i += 1
        continue
      }
      None => ()
    }
    match strip_ascii_prefix(arg, "-t=") {
      Some(raw_target) => {
        match @sql.parse_target_option(raw_target) {
          Ok(d) => target = d
          Err(e) => return make_ext_arg_err(e.message, e.hint, fallback_ef)
        }
        i += 1
        continue
      }
      None => ()
    }
    if arg == "--error-format" {
      let raw_val = match next_separated_value(args, i) {
        Some(v) => v
        None =>
          return make_ext_arg_err(
            "missing value for `--error-format`",
            Some("expected `text` or `json`"),
            fallback_ef,
          )
      }
      match parse_error_format_value(raw_val) {
        Some(parsed) => ef = parsed
        None =>
          return make_ext_arg_err(
            "invalid value `\{raw_val}` for `--error-format`",
            Some("expected `text` or `json`"),
            fallback_ef,
          )
      }
      i += 2
      continue
    }
    match strip_ascii_prefix(arg, "--error-format=") {
      Some(val) => {
        match parse_error_format_value(val) {
          Some(parsed) => ef = parsed
          None =>
            return make_ext_arg_err(
              "invalid value `\{val}` for `--error-format`",
              Some("expected `text` or `json`"),
              fallback_ef,
            )
        }
        i += 1
        continue
      }
      None => ()
    }
    match
      try_consume_schema_json(args, i, schema_catalog is Some(_), fallback_ef) {
      SchemaOptionMatched(catalog, next_i) => {
        schema_catalog = Some(catalog)
        i = next_i
        continue
      }
      SchemaOptionFailed(e) => return Err(e)
      SchemaOptionNotMatched => ()
    }
    match
      try_consume_compiler_setting(
        "plan", true, true, true, args, i, settings, fallback_ef,
      ) {
      Consumed(next_i, new_settings) => {
        settings = new_settings
        i = next_i
        continue
      }
      Failed(e) => return Err(e)
      NotMatched => ()
    }
    if arg == "-" {
      inputs.push(Stdin)
      i += 1
      continue
    }
    if arg.has_prefix("-") {
      return make_ext_arg_err(
        "unknown option `\{arg}` for `plan`",
        Some("run `moonprql help plan` for usage"),
        fallback_ef,
      )
    }
    if arg.is_empty() {
      return empty_input_path_err(fallback_ef)
    }
    inputs.push(File(arg))
    i += 1
  }
  if saw_help {
    return Ok({
      command: Legacy(Help(Some("plan"))),
      settings: CompilerSettings::default(),
      error_format: ef,
      schema: None,
    })
  }
  if inputs.length() > 1 {
    return make_ext_arg_err(
      "`plan` accepts at most one input file, got \{inputs.length()}",
      Some("run `moonprql help plan` for usage"),
      fallback_ef,
    )
  }
  let input = if inputs.is_empty() { Stdin } else { inputs[0] }
  let plan_cmd : PlanCommand = { target, compact, no_signature, json, input, }
  Ok({
    command: Plan(plan_cmd),
    settings,
    error_format: ef,
    schema: schema_catalog,
  })
}

///|
fn parse_inspect_args(
  subcommand : String,
  args : Array[String],
  start : Int32,
  initial_ef : ErrorFormat,
  fallback_ef : ErrorFormat,
) -> Result[ParsedRun, ArgError] {
  let allow_semantic = subcommand == "resolve" || subcommand == "lineage"
  let mut json = false
  let mut detailed = false
  let mut ef = initial_ef
  let mut settings = CompilerSettings::default()
  let mut saw_help = false
  let mut schema_catalog : @semantic.SchemaCatalog? = None
  let inputs : Array[InputSource] = []
  let mut after_double_dash = false
  let mut i = start
  let n = args.length()
  while i < n {
    let arg = args[i]
    if after_double_dash {
      if arg.is_empty() {
        return empty_input_path_err(fallback_ef)
      }
      inputs.push(File(arg))
      i += 1
      continue
    }
    if arg == "--" {
      after_double_dash = true
      i += 1
      continue
    }
    if arg == "-h" || arg == "--help" {
      saw_help = true
      i += 1
      continue
    }
    if arg == "--json" {
      json = true
      i += 1
      continue
    }
    if arg == "--detailed" {
      if subcommand != "lineage" {
        return make_ext_arg_err(
          "option `--detailed` is not applicable to `\{subcommand}`",
          Some("`--detailed` is only supported by `lineage`"),
          fallback_ef,
        )
      }
      detailed = true
      i += 1
      continue
    }
    if arg == "--error-format" {
      let raw_val = match next_separated_value(args, i) {
        Some(v) => v
        None =>
          return make_ext_arg_err(
            "missing value for `--error-format`",
            Some("expected `text` or `json`"),
            fallback_ef,
          )
      }
      match parse_error_format_value(raw_val) {
        Some(parsed) => ef = parsed
        None =>
          return make_ext_arg_err(
            "invalid value `\{raw_val}` for `--error-format`",
            Some("expected `text` or `json`"),
            fallback_ef,
          )
      }
      i += 2
      continue
    }
    match strip_ascii_prefix(arg, "--error-format=") {
      Some(val) => {
        match parse_error_format_value(val) {
          Some(parsed) => ef = parsed
          None =>
            return make_ext_arg_err(
              "invalid value `\{val}` for `--error-format`",
              Some("expected `text` or `json`"),
              fallback_ef,
            )
        }
        i += 1
        continue
      }
      None => ()
    }
    if subcommand == "parse" &&
      (arg == "--schema-json" || arg.has_prefix("--schema-json=")) {
      return make_ext_arg_err(
        "option `--schema-json` is not applicable to `parse`",
        Some(
          "`--schema-json` is only supported by: compile, plan, resolve, lineage",
        ),
        fallback_ef,
      )
    }
    match
      try_consume_schema_json(args, i, schema_catalog is Some(_), fallback_ef) {
      SchemaOptionMatched(catalog, next_i) => {
        schema_catalog = Some(catalog)
        i = next_i
        continue
      }
      SchemaOptionFailed(e) => return Err(e)
      SchemaOptionNotMatched => ()
    }
    match
      try_consume_compiler_setting(
        subcommand, true, allow_semantic, false, args, i, settings, fallback_ef,
      ) {
      Consumed(next_i, new_settings) => {
        settings = new_settings
        i = next_i
        continue
      }
      Failed(e) => return Err(e)
      NotMatched => ()
    }
    if arg == "-" {
      inputs.push(Stdin)
      i += 1
      continue
    }
    if arg.has_prefix("-") {
      return make_ext_arg_err(
        "unknown option `\{arg}` for `\{subcommand}`",
        Some("run `moonprql help \{subcommand}` for usage"),
        fallback_ef,
      )
    }
    if arg.is_empty() {
      return empty_input_path_err(fallback_ef)
    }
    inputs.push(File(arg))
    i += 1
  }
  if saw_help {
    return Ok({
      command: Legacy(Help(Some(subcommand))),
      settings: CompilerSettings::default(),
      error_format: ef,
      schema: None,
    })
  }
  if inputs.length() > 1 {
    return make_ext_arg_err(
      "`\{subcommand}` accepts at most one input file, got \{inputs.length()}",
      Some("run `moonprql help \{subcommand}` for usage"),
      fallback_ef,
    )
  }
  let input = if inputs.is_empty() { Stdin } else { inputs[0] }
  let cmd : ExtendedCommand = if subcommand == "lineage" && detailed {
    LineageDetailed({ json, detailed: true, input, })
  } else {
    let inspect_cmd : InspectCommand = { json, input, }
    match subcommand {
      "parse" => Legacy(Command::Parse(inspect_cmd))
      "resolve" => Legacy(Command::Resolve(inspect_cmd))
      _ => Legacy(Command::Lineage(inspect_cmd))
    }
  }
  Ok({ command: cmd, settings, error_format: ef, schema: schema_catalog, })
}

///|
fn parse_fmt_args(
  args : Array[String],
  start : Int32,
  initial_ef : ErrorFormat,
  fallback_ef : ErrorFormat,
) -> Result[ParsedRun, ArgError] {
  let mut check = false
  let mut write = false
  let mut ef = initial_ef
  let mut settings = CompilerSettings::default()
  let mut saw_help = false
  let inputs : Array[InputSource] = []
  let mut after_double_dash = false
  let mut i = start
  let n = args.length()
  while i < n {
    let arg = args[i]
    if after_double_dash {
      if arg.is_empty() {
        return empty_input_path_err(fallback_ef)
      }
      inputs.push(File(arg))
      i += 1
      continue
    }
    if arg == "--" {
      after_double_dash = true
      i += 1
      continue
    }
    if arg == "-h" || arg == "--help" {
      saw_help = true
      i += 1
      continue
    }
    if arg == "--check" {
      check = true
      i += 1
      continue
    }
    if arg == "--write" || arg == "-w" {
      write = true
      i += 1
      continue
    }
    if arg == "--error-format" {
      let raw_val = match next_separated_value(args, i) {
        Some(v) => v
        None =>
          return make_ext_arg_err(
            "missing value for `--error-format`",
            Some("expected `text` or `json`"),
            fallback_ef,
          )
      }
      match parse_error_format_value(raw_val) {
        Some(parsed) => ef = parsed
        None =>
          return make_ext_arg_err(
            "invalid value `\{raw_val}` for `--error-format`",
            Some("expected `text` or `json`"),
            fallback_ef,
          )
      }
      i += 2
      continue
    }
    match strip_ascii_prefix(arg, "--error-format=") {
      Some(val) => {
        match parse_error_format_value(val) {
          Some(parsed) => ef = parsed
          None =>
            return make_ext_arg_err(
              "invalid value `\{val}` for `--error-format`",
              Some("expected `text` or `json`"),
              fallback_ef,
            )
        }
        i += 1
        continue
      }
      None => ()
    }
    match
      try_consume_compiler_setting(
        "fmt", true, false, false, args, i, settings, fallback_ef,
      ) {
      Consumed(next_i, new_settings) => {
        settings = new_settings
        i = next_i
        continue
      }
      Failed(e) => return Err(e)
      NotMatched => ()
    }
    if arg == "-" {
      inputs.push(Stdin)
      i += 1
      continue
    }
    if arg.has_prefix("-") {
      return make_ext_arg_err(
        "unknown option `\{arg}` for `fmt`",
        Some("run `moonprql help fmt` for usage"),
        fallback_ef,
      )
    }
    if arg.is_empty() {
      return empty_input_path_err(fallback_ef)
    }
    inputs.push(File(arg))
    i += 1
  }
  if saw_help {
    return Ok({
      command: Legacy(Help(Some("fmt"))),
      settings: CompilerSettings::default(),
      error_format: ef,
      schema: None,
    })
  }
  if check && write {
    return make_ext_arg_err(
      "cannot combine `--check` and `--write`",
      Some(
        "use `--check` to verify formatting or `--write` to update files in place",
      ),
      fallback_ef,
    )
  }
  let mut stdin_count = 0
  for item in inputs {
    match item {
      Stdin => stdin_count += 1
      File(_) => ()
    }
  }
  if stdin_count > 1 {
    return make_ext_arg_err(
      "stdin (`-`) cannot be specified more than once",
      Some("pass `-` at most once"),
      fallback_ef,
    )
  }
  let mode : FmtMode = if check {
    Check
  } else if write {
    Write
  } else {
    Stdout
  }
  match mode {
    Write => {
      if inputs.is_empty() {
        return make_ext_arg_err(
          "`fmt --write` requires at least one file path",
          Some("pass one or more file paths to format in place"),
          fallback_ef,
        )
      }
      if stdin_count > 0 {
        return make_ext_arg_err(
          "`fmt --write` cannot be used with stdin (`-`)",
          Some(
            "pass file paths to `--write`, or omit `--write` to write formatted output to stdout",
          ),
          fallback_ef,
        )
      }
    }
    Stdout => {
      if inputs.length() > 1 {
        return make_ext_arg_err(
          "`fmt` without `--check` or `--write` accepts at most one input, got \{inputs.length()}",
          Some("pass `--check` or `--write` to format multiple files"),
          fallback_ef,
        )
      }
      if inputs.is_empty() {
        inputs.push(Stdin)
      }
    }
    Check => if inputs.is_empty() { inputs.push(Stdin) }
  }
  Ok({
    command: Legacy(Fmt({ mode, inputs, })),
    settings,
    error_format: ef,
    schema: None,
  })
}

///|
fn parse_targets_args(
  args : Array[String],
  start : Int32,
  initial_ef : ErrorFormat,
  fallback_ef : ErrorFormat,
) -> Result[ParsedRun, ArgError] {
  let mut json = false
  let mut ef = initial_ef
  let mut saw_help = false
  let mut after_double_dash = false
  let mut i = start
  let n = args.length()
  while i < n {
    let arg = args[i]
    if after_double_dash {
      return make_ext_arg_err(
        "`targets` does not accept positional argument `\{arg}`",
        Some("run `moonprql help targets` for usage"),
        fallback_ef,
      )
    }
    if arg == "--" {
      after_double_dash = true
      i += 1
      continue
    }
    if arg == "-h" || arg == "--help" {
      saw_help = true
      i += 1
      continue
    }
    if arg == "--json" {
      json = true
      i += 1
      continue
    }
    if arg == "--error-format" {
      let raw_val = match next_separated_value(args, i) {
        Some(v) => v
        None =>
          return make_ext_arg_err(
            "missing value for `--error-format`",
            Some("expected `text` or `json`"),
            fallback_ef,
          )
      }
      match parse_error_format_value(raw_val) {
        Some(parsed) => ef = parsed
        None =>
          return make_ext_arg_err(
            "invalid value `\{raw_val}` for `--error-format`",
            Some("expected `text` or `json`"),
            fallback_ef,
          )
      }
      i += 2
      continue
    }
    match strip_ascii_prefix(arg, "--error-format=") {
      Some(val) => {
        match parse_error_format_value(val) {
          Some(parsed) => ef = parsed
          None =>
            return make_ext_arg_err(
              "invalid value `\{val}` for `--error-format`",
              Some("expected `text` or `json`"),
              fallback_ef,
            )
        }
        i += 1
        continue
      }
      None => ()
    }
    match
      try_consume_compiler_setting(
        "targets",
        false,
        false,
        false,
        args,
        i,
        CompilerSettings::default(),
        fallback_ef,
      ) {
      Failed(e) => return Err(e)
      _ => ()
    }
    if arg.has_prefix("-") {
      return make_ext_arg_err(
        "unknown option `\{arg}` for `targets`",
        Some("run `moonprql help targets` for usage"),
        fallback_ef,
      )
    }
    return make_ext_arg_err(
      "`targets` does not accept positional argument `\{arg}`",
      Some("run `moonprql help targets` for usage"),
      fallback_ef,
    )
  }
  if saw_help {
    return Ok({
      command: Legacy(Help(Some("targets"))),
      settings: CompilerSettings::default(),
      error_format: ef,
      schema: None,
    })
  }
  Ok({
    command: Legacy(Targets(json)),
    settings: CompilerSettings::default(),
    error_format: ef,
    schema: None,
  })
}

///|
fn parse_version_args(
  args : Array[String],
  start : Int32,
  initial_ef : ErrorFormat,
  fallback_ef : ErrorFormat,
) -> Result[ParsedRun, ArgError] {
  let mut ef = initial_ef
  let mut saw_help = false
  let mut after_double_dash = false
  let mut i = start
  let n = args.length()
  while i < n {
    let arg = args[i]
    if after_double_dash {
      return make_ext_arg_err(
        "`version` does not accept positional argument `\{arg}`",
        Some("run `moonprql help version` for usage"),
        fallback_ef,
      )
    }
    if arg == "--" {
      after_double_dash = true
      i += 1
      continue
    }
    if arg == "-h" || arg == "--help" {
      saw_help = true
      i += 1
      continue
    }
    if arg == "--error-format" {
      let raw_val = match next_separated_value(args, i) {
        Some(v) => v
        None =>
          return make_ext_arg_err(
            "missing value for `--error-format`",
            Some("expected `text` or `json`"),
            fallback_ef,
          )
      }
      match parse_error_format_value(raw_val) {
        Some(parsed) => ef = parsed
        None =>
          return make_ext_arg_err(
            "invalid value `\{raw_val}` for `--error-format`",
            Some("expected `text` or `json`"),
            fallback_ef,
          )
      }
      i += 2
      continue
    }
    match strip_ascii_prefix(arg, "--error-format=") {
      Some(val) => {
        match parse_error_format_value(val) {
          Some(parsed) => ef = parsed
          None =>
            return make_ext_arg_err(
              "invalid value `\{val}` for `--error-format`",
              Some("expected `text` or `json`"),
              fallback_ef,
            )
        }
        i += 1
        continue
      }
      None => ()
    }
    match
      try_consume_compiler_setting(
        "version",
        false,
        false,
        false,
        args,
        i,
        CompilerSettings::default(),
        fallback_ef,
      ) {
      Failed(e) => return Err(e)
      _ => ()
    }
    if arg.has_prefix("-") {
      return make_ext_arg_err(
        "unknown option `\{arg}` for `version`",
        Some("run `moonprql help version` for usage"),
        fallback_ef,
      )
    }
    return make_ext_arg_err(
      "`version` does not accept positional argument `\{arg}`",
      Some("run `moonprql help version` for usage"),
      fallback_ef,
    )
  }
  if saw_help {
    return Ok({
      command: Legacy(Help(Some("version"))),
      settings: CompilerSettings::default(),
      error_format: ef,
      schema: None,
    })
  }
  Ok({
    command: Legacy(Version),
    settings: CompilerSettings::default(),
    error_format: ef,
    schema: None,
  })
}

///|
fn parse_help_args(
  args : Array[String],
  start : Int32,
  initial_ef : ErrorFormat,
  fallback_ef : ErrorFormat,
) -> Result[ParsedRun, ArgError] {
  let mut ef = initial_ef
  let mut topic : String? = None
  let mut saw_help = false
  let mut after_double_dash = false
  let mut i = start
  let n = args.length()
  while i < n {
    let arg = args[i]
    if !after_double_dash && arg == "--" {
      after_double_dash = true
      i += 1
      continue
    }
    if !after_double_dash && (arg == "-h" || arg == "--help") {
      saw_help = true
      i += 1
      continue
    }
    if !after_double_dash && arg == "--error-format" {
      let raw_val = match next_separated_value(args, i) {
        Some(v) => v
        None =>
          return make_ext_arg_err(
            "missing value for `--error-format`",
            Some("expected `text` or `json`"),
            fallback_ef,
          )
      }
      match parse_error_format_value(raw_val) {
        Some(parsed) => ef = parsed
        None =>
          return make_ext_arg_err(
            "invalid value `\{raw_val}` for `--error-format`",
            Some("expected `text` or `json`"),
            fallback_ef,
          )
      }
      i += 2
      continue
    }
    if !after_double_dash {
      match strip_ascii_prefix(arg, "--error-format=") {
        Some(val) => {
          match parse_error_format_value(val) {
            Some(parsed) => ef = parsed
            None =>
              return make_ext_arg_err(
                "invalid value `\{val}` for `--error-format`",
                Some("expected `text` or `json`"),
                fallback_ef,
              )
          }
          i += 1
          continue
        }
        None => ()
      }
      match
        try_consume_compiler_setting(
          "help",
          false,
          false,
          false,
          args,
          i,
          CompilerSettings::default(),
          fallback_ef,
        ) {
        Failed(e) => return Err(e)
        _ => ()
      }
      if arg.has_prefix("-") {
        return make_ext_arg_err(
          "unknown option `\{arg}` for `help`",
          Some("run `moonprql help` for usage"),
          fallback_ef,
        )
      }
    }
    match topic {
      None =>
        if is_known_subcommand(arg) {
          topic = Some(arg)
        } else {
          return make_ext_arg_err(
            "unknown help topic `\{arg}`",
            Some(
              "valid commands are: compile, plan, parse, resolve, lineage, fmt, targets, version, help",
            ),
            fallback_ef,
          )
        }
      Some(_) =>
        return make_ext_arg_err(
          "`help` accepts at most one subcommand topic",
          Some("run `moonprql help` for usage"),
          fallback_ef,
        )
    }
    i += 1
  }
  if saw_help {
    return Ok({
      command: Legacy(Help(None)),
      settings: CompilerSettings::default(),
      error_format: ef,
      schema: None,
    })
  }
  Ok({
    command: Legacy(Help(topic)),
    settings: CompilerSettings::default(),
    error_format: ef,
    schema: None,
  })
}

///|
/// Internal schema-aware parser shared by the legacy and schema-aware public entry points.
fn parse_args_internal(args : Array[String]) -> Result[ParsedRun, ArgError] {
  let opt_args : Array[String?] = [ for a in args => Some(a) ]
  let fallback_ef = detect_error_format(opt_args)
  let mut ef : ErrorFormat = Text
  let mut i = 0
  let n = args.length()
  while i < n {
    let arg = args[i]
    if arg == "--" {
      return make_ext_arg_err(
        "missing subcommand before `--`",
        Some(
          "expected one of: compile, plan, parse, resolve, lineage, fmt, targets, version, help",
        ),
        fallback_ef,
      )
    }
    if arg == "-h" || arg == "--help" {
      return parse_help_args(args, i + 1, ef, fallback_ef)
    }
    if arg == "-V" || arg == "--version" {
      return parse_version_args(args, i + 1, ef, fallback_ef)
    }
    if arg == "--error-format" {
      let raw_val = match next_separated_value(args, i) {
        Some(v) => v
        None =>
          return make_ext_arg_err(
            "missing value for `--error-format`",
            Some("expected `text` or `json`"),
            fallback_ef,
          )
      }
      match parse_error_format_value(raw_val) {
        Some(parsed) => ef = parsed
        None =>
          return make_ext_arg_err(
            "invalid value `\{raw_val}` for `--error-format`",
            Some("expected `text` or `json`"),
            fallback_ef,
          )
      }
      i += 2
      continue
    }
    match strip_ascii_prefix(arg, "--error-format=") {
      Some(val) => {
        match parse_error_format_value(val) {
          Some(parsed) => ef = parsed
          None =>
            return make_ext_arg_err(
              "invalid value `\{val}` for `--error-format`",
              Some("expected `text` or `json`"),
              fallback_ef,
            )
        }
        i += 1
        continue
      }
      None => ()
    }
    if arg.has_prefix("-") {
      return make_ext_arg_err(
        "unknown option `\{arg}`",
        Some("run `moonprql help` for usage"),
        fallback_ef,
      )
    }
    match arg {
      "compile" => return parse_compile_args(args, i + 1, ef, fallback_ef)
      "plan" => return parse_plan_args(args, i + 1, ef, fallback_ef)
      "parse" =>
        return parse_inspect_args("parse", args, i + 1, ef, fallback_ef)
      "resolve" =>
        return parse_inspect_args("resolve", args, i + 1, ef, fallback_ef)
      "lineage" =>
        return parse_inspect_args("lineage", args, i + 1, ef, fallback_ef)
      "fmt" => return parse_fmt_args(args, i + 1, ef, fallback_ef)
      "targets" => return parse_targets_args(args, i + 1, ef, fallback_ef)
      "version" => return parse_version_args(args, i + 1, ef, fallback_ef)
      "help" => return parse_help_args(args, i + 1, ef, fallback_ef)
      _ =>
        return make_ext_arg_err(
          "unknown subcommand `\{arg}`",
          Some(
            "expected one of: compile, plan, parse, resolve, lineage, fmt, targets, version, help",
          ),
          fallback_ef,
        )
    }
  }
  make_ext_arg_err(
    "missing subcommand",
    Some("run `moonprql help` for usage"),
    fallback_ef,
  )
}

///|
/// Parse and validate extended CLI arguments (excluding `argv[0]`), including
/// `plan`, `lineage --detailed`, semantic/SQL policy flags, and `--max-*` limits.
/// `--schema-json` is rejected here because `ExtendedParsedArgs` has no schema
/// field; call `parse_extended_args_with_schema` for schema-aware invocations.
pub fn parse_extended_args(
  args : Array[String],
) -> Result[ExtendedParsedArgs, ArgError] {
  match parse_args_internal(args) {
    Err(e) => Err(e)
    Ok(run) =>
      match run.schema {
        None =>
          Ok({
            command: run.command,
            settings: run.settings,
            error_format: run.error_format,
          })
        Some(_) =>
          Err({
            message: "option `--schema-json` requires schema-aware parsing",
            hint: Some(
              "call `@cli.parse_extended_args_with_schema` to parse `--schema-json` invocations",
            ),
            error_format: run.error_format,
          })
      }
  }
}

///|
/// Parse and validate extended CLI arguments including an optional validated
/// `--schema-json` catalog, preserving the legacy `ExtendedCommand` variant set.
pub fn parse_extended_args_with_schema(
  args : Array[String],
) -> Result[ExtendedParsedArgsWithSchema, ArgError] {
  match parse_args_internal(args) {
    Err(e) => Err(e)
    Ok(run) =>
      Ok({
        command: run.command,
        settings: run.settings,
        error_format: run.error_format,
        schema: run.schema,
      })
  }
}

///|
/// Legacy source-compatible CLI argument parser preserving `ParsedArgs` / `Command`.
/// Explicitly rejects extended commands (`plan`, `lineage --detailed`) or non-default
/// policy/limit flags instead of silently dropping them.
pub fn parse_args(args : Array[String]) -> Result[ParsedArgs, ArgError] {
  match parse_extended_args(args) {
    Err(e) => Err(e)
    Ok(ext) =>
      match ext.command {
        Legacy(cmd) if ext.settings == CompilerSettings::default() =>
          Ok({ command: cmd, error_format: ext.error_format, })
        _ =>
          Err({
            message: "extended command or compiler policy/limit options cannot be represented by legacy `parse_args`",
            hint: Some(
              "call `@cli.parse_extended_args` to handle `plan`, `lineage --detailed`, policies, and `--max-*` limits",
            ),
            error_format: ext.error_format,
          })
      }
  }
}
