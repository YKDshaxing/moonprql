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
fn is_known_subcommand(s : String) -> Bool {
  match s {
    "compile"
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
/// the exact same separated option-value rules as `parse_args`:
/// - `None` entries represent undecodable raw OS arguments (skipped without aborting);
/// - values consumed by `-t`/`--target`/`-o`/`--output` under `compile` are skipped;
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
          subcommand == "compile" &&
          (arg == "-t" || arg == "--target" || arg == "-o" || arg == "--output") {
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
fn make_arg_err(
  message : String,
  hint : String?,
  error_format : ErrorFormat,
) -> Result[ParsedArgs, ArgError] {
  Err({ message, hint, error_format, })
}

///|
fn empty_input_path_err(
  fallback_ef : ErrorFormat,
) -> Result[ParsedArgs, ArgError] {
  make_arg_err(
    "input file path cannot be empty",
    Some("provide a non-empty file path or `-` for stdin"),
    fallback_ef,
  )
}

///|
fn parse_compile_args(
  args : Array[String],
  start : Int32,
  initial_ef : ErrorFormat,
  fallback_ef : ErrorFormat,
) -> Result[ParsedArgs, ArgError] {
  let mut target : @sql.Dialect? = None
  let mut compact = false
  let mut no_signature = false
  let mut output : String? = None
  let mut ef = initial_ef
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
      return Ok({ command: Help(Some("compile")), error_format: ef, })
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
          return make_arg_err(
            "missing value for `\{arg}`",
            Some(
              "expected one of: sql.generic, sql.sqlite, sql.postgres, sql.mysql, sql.duckdb, sql.clickhouse, sql.bigquery, sql.ansi, sql.mssql, sql.snowflake, sql.redshift, sql.glaredb, sql.oracle, sql.any",
            ),
            fallback_ef,
          )
      }
      match @sql.parse_target_option(raw_target) {
        Ok(d) => target = d
        Err(e) => return make_arg_err(e.message, e.hint, fallback_ef)
      }
      i += 2
      continue
    }
    match strip_ascii_prefix(arg, "--target=") {
      Some(raw_target) => {
        match @sql.parse_target_option(raw_target) {
          Ok(d) => target = d
          Err(e) => return make_arg_err(e.message, e.hint, fallback_ef)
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
          Err(e) => return make_arg_err(e.message, e.hint, fallback_ef)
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
          return make_arg_err(
            "missing value for `\{arg}`",
            Some(
              "provide an output file path, `-` for stdout, or `\{arg}=--` for a literal file named `--`",
            ),
            fallback_ef,
          )
      }
      if out_path.is_empty() {
        return make_arg_err(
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
          return make_arg_err(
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
          return make_arg_err(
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
          return make_arg_err(
            "missing value for `--error-format`",
            Some("expected `text` or `json`"),
            fallback_ef,
          )
      }
      match parse_error_format_value(raw_val) {
        Some(parsed) => ef = parsed
        None =>
          return make_arg_err(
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
            return make_arg_err(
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
    if arg == "-" {
      inputs.push(Stdin)
      i += 1
      continue
    }
    if arg.has_prefix("-") {
      return make_arg_err(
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
  if inputs.length() > 1 {
    return make_arg_err(
      "`compile` accepts at most one input file, got \{inputs.length()}",
      Some("run `moonprql help compile` for usage"),
      fallback_ef,
    )
  }
  let input = if inputs.is_empty() { Stdin } else { inputs[0] }
  Ok({
    command: Compile({ target, compact, no_signature, output, input, }),
    error_format: ef,
  })
}

///|
fn parse_inspect_args(
  subcommand : String,
  args : Array[String],
  start : Int32,
  initial_ef : ErrorFormat,
  fallback_ef : ErrorFormat,
) -> Result[ParsedArgs, ArgError] {
  let mut json = false
  let mut ef = initial_ef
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
      return Ok({ command: Help(Some(subcommand)), error_format: ef, })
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
          return make_arg_err(
            "missing value for `--error-format`",
            Some("expected `text` or `json`"),
            fallback_ef,
          )
      }
      match parse_error_format_value(raw_val) {
        Some(parsed) => ef = parsed
        None =>
          return make_arg_err(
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
            return make_arg_err(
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
    if arg == "-" {
      inputs.push(Stdin)
      i += 1
      continue
    }
    if arg.has_prefix("-") {
      return make_arg_err(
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
  if inputs.length() > 1 {
    return make_arg_err(
      "`\{subcommand}` accepts at most one input file, got \{inputs.length()}",
      Some("run `moonprql help \{subcommand}` for usage"),
      fallback_ef,
    )
  }
  let input = if inputs.is_empty() { Stdin } else { inputs[0] }
  let inspect_cmd : InspectCommand = { json, input, }
  let cmd = match subcommand {
    "parse" => Command::Parse(inspect_cmd)
    "resolve" => Command::Resolve(inspect_cmd)
    _ => Command::Lineage(inspect_cmd)
  }
  Ok({ command: cmd, error_format: ef, })
}

///|
fn parse_fmt_args(
  args : Array[String],
  start : Int32,
  initial_ef : ErrorFormat,
  fallback_ef : ErrorFormat,
) -> Result[ParsedArgs, ArgError] {
  let mut check = false
  let mut write = false
  let mut ef = initial_ef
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
      return Ok({ command: Help(Some("fmt")), error_format: ef, })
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
          return make_arg_err(
            "missing value for `--error-format`",
            Some("expected `text` or `json`"),
            fallback_ef,
          )
      }
      match parse_error_format_value(raw_val) {
        Some(parsed) => ef = parsed
        None =>
          return make_arg_err(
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
            return make_arg_err(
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
    if arg == "-" {
      inputs.push(Stdin)
      i += 1
      continue
    }
    if arg.has_prefix("-") {
      return make_arg_err(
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
  if check && write {
    return make_arg_err(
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
    return make_arg_err(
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
        return make_arg_err(
          "`fmt --write` requires at least one file path",
          Some("pass one or more file paths to format in place"),
          fallback_ef,
        )
      }
      if stdin_count > 0 {
        return make_arg_err(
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
        return make_arg_err(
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
  Ok({ command: Fmt({ mode, inputs, }), error_format: ef, })
}

///|
fn parse_targets_args(
  args : Array[String],
  start : Int32,
  initial_ef : ErrorFormat,
  fallback_ef : ErrorFormat,
) -> Result[ParsedArgs, ArgError] {
  let mut json = false
  let mut ef = initial_ef
  let mut after_double_dash = false
  let mut i = start
  let n = args.length()
  while i < n {
    let arg = args[i]
    if after_double_dash {
      return make_arg_err(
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
      return Ok({ command: Help(Some("targets")), error_format: ef, })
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
          return make_arg_err(
            "missing value for `--error-format`",
            Some("expected `text` or `json`"),
            fallback_ef,
          )
      }
      match parse_error_format_value(raw_val) {
        Some(parsed) => ef = parsed
        None =>
          return make_arg_err(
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
            return make_arg_err(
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
      return make_arg_err(
        "unknown option `\{arg}` for `targets`",
        Some("run `moonprql help targets` for usage"),
        fallback_ef,
      )
    }
    return make_arg_err(
      "`targets` does not accept positional argument `\{arg}`",
      Some("run `moonprql help targets` for usage"),
      fallback_ef,
    )
  }
  Ok({ command: Targets(json), error_format: ef, })
}

///|
fn parse_version_args(
  args : Array[String],
  start : Int32,
  initial_ef : ErrorFormat,
  fallback_ef : ErrorFormat,
) -> Result[ParsedArgs, ArgError] {
  let mut ef = initial_ef
  let mut after_double_dash = false
  let mut i = start
  let n = args.length()
  while i < n {
    let arg = args[i]
    if after_double_dash {
      return make_arg_err(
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
      return Ok({ command: Help(Some("version")), error_format: ef, })
    }
    if arg == "--error-format" {
      let raw_val = match next_separated_value(args, i) {
        Some(v) => v
        None =>
          return make_arg_err(
            "missing value for `--error-format`",
            Some("expected `text` or `json`"),
            fallback_ef,
          )
      }
      match parse_error_format_value(raw_val) {
        Some(parsed) => ef = parsed
        None =>
          return make_arg_err(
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
            return make_arg_err(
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
      return make_arg_err(
        "unknown option `\{arg}` for `version`",
        Some("run `moonprql help version` for usage"),
        fallback_ef,
      )
    }
    return make_arg_err(
      "`version` does not accept positional argument `\{arg}`",
      Some("run `moonprql help version` for usage"),
      fallback_ef,
    )
  }
  Ok({ command: Version, error_format: ef, })
}

///|
fn parse_help_args(
  args : Array[String],
  start : Int32,
  initial_ef : ErrorFormat,
  fallback_ef : ErrorFormat,
) -> Result[ParsedArgs, ArgError] {
  let mut ef = initial_ef
  let mut topic : String? = None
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
      return Ok({ command: Help(None), error_format: ef, })
    }
    if !after_double_dash && arg == "--error-format" {
      let raw_val = match next_separated_value(args, i) {
        Some(v) => v
        None =>
          return make_arg_err(
            "missing value for `--error-format`",
            Some("expected `text` or `json`"),
            fallback_ef,
          )
      }
      match parse_error_format_value(raw_val) {
        Some(parsed) => ef = parsed
        None =>
          return make_arg_err(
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
              return make_arg_err(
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
        return make_arg_err(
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
          return make_arg_err(
            "unknown help topic `\{arg}`",
            Some(
              "valid commands are: compile, parse, resolve, lineage, fmt, targets, version, help",
            ),
            fallback_ef,
          )
        }
      Some(_) =>
        return make_arg_err(
          "`help` accepts at most one subcommand topic",
          Some("run `moonprql help` for usage"),
          fallback_ef,
        )
    }
    i += 1
  }
  Ok({ command: Help(topic), error_format: ef, })
}

///|
/// Parse and validate CLI arguments (excluding `argv[0]`) completely before any I/O.
pub fn parse_args(args : Array[String]) -> Result[ParsedArgs, ArgError] {
  let opt_args : Array[String?] = [ for a in args => Some(a) ]
  let fallback_ef = detect_error_format(opt_args)
  let mut ef : ErrorFormat = Text
  let mut i = 0
  let n = args.length()
  while i < n {
    let arg = args[i]
    if arg == "--" {
      return make_arg_err(
        "missing subcommand before `--`",
        Some(
          "expected one of: compile, parse, resolve, lineage, fmt, targets, version, help",
        ),
        fallback_ef,
      )
    }
    if arg == "-h" || arg == "--help" {
      return Ok({ command: Help(None), error_format: ef, })
    }
    if arg == "-V" || arg == "--version" {
      return parse_version_args(args, i + 1, ef, fallback_ef)
    }
    if arg == "--error-format" {
      let raw_val = match next_separated_value(args, i) {
        Some(v) => v
        None =>
          return make_arg_err(
            "missing value for `--error-format`",
            Some("expected `text` or `json`"),
            fallback_ef,
          )
      }
      match parse_error_format_value(raw_val) {
        Some(parsed) => ef = parsed
        None =>
          return make_arg_err(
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
            return make_arg_err(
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
      return make_arg_err(
        "unknown option `\{arg}`",
        Some("run `moonprql help` for usage"),
        fallback_ef,
      )
    }
    match arg {
      "compile" => return parse_compile_args(args, i + 1, ef, fallback_ef)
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
        return make_arg_err(
          "unknown subcommand `\{arg}`",
          Some(
            "expected one of: compile, parse, resolve, lineage, fmt, targets, version, help",
          ),
          fallback_ef,
        )
    }
  }
  make_arg_err(
    "missing subcommand",
    Some("run `moonprql help` for usage"),
    fallback_ef,
  )
}
