///|
/// Supported input formats for `from_text` / `std.from_text`.
priv enum FromTextFormat {
  Csv
  Json
}

///|
/// Check whether `(first_stage, second_stage)` is a valid piped `from_text` start
/// (e.g. `"a,b\n1,2" | from_text` or `raw_var | from_text format:json`).
/// Returns `Some((named_args, span))` only when `first_stage` is NOT already a
/// `from`/`from_text` relation producer and `second_stage` is a 0-positional-arg
/// `from_text` call not shadowed by a user binding.
fn Resolver::match_piped_from_text_stage(
  self : Resolver,
  first_stage : @syntax.Expr,
  second_stage : @syntax.Expr,
  ctx : EvalCtx,
) -> Result[(Array[@syntax.NamedArg], @syntax.Span)?, SemanticError] {
  let first_u = strip_parens(first_stage)
  match first_u.kind {
    FuncCall(callee, _, _) =>
      match self.is_relation_producer_call(callee, ctx) {
        Ok(true) => return Ok(None)
        Ok(false) => ()
        Err(e) => return Err(e)
      }
    _ => ()
  }
  let u = strip_parens(second_stage)
  match u.kind {
    Ident(parts) =>
      match self.resolve_env_lookup(ctx.env, parts, u.span) {
        Ok(Some(StdTransform("from_text"))) => Ok(Some(([], u.span)))
        Ok(Some(_)) => Ok(None)
        Ok(None) =>
          if lookup_transform_name(parts) == Some("from_text") {
            Ok(Some(([], u.span)))
          } else {
            Ok(None)
          }
        Err(e) => Err(e)
      }
    FuncCall(callee, args, named_args) => {
      if !args.is_empty() {
        return Ok(None)
      }
      let callee_u = strip_parens(callee)
      match callee_u.kind {
        Ident(parts) =>
          match self.resolve_env_lookup(ctx.env, parts, callee_u.span) {
            Ok(Some(StdTransform("from_text"))) =>
              Ok(Some((named_args, u.span)))
            Ok(Some(_)) => Ok(None)
            Ok(None) =>
              if lookup_transform_name(parts) == Some("from_text") {
                Ok(Some((named_args, u.span)))
              } else {
                Ok(None)
              }
            Err(e) => Err(e)
          }
        _ => Ok(None)
      }
    }
    _ => Ok(None)
  }
}

///|
/// Resolve a constant string argument for `from_text` or `read_*`, iteratively
/// unwrapping parentheses, function parameter thunks (`Param`), and scalar `let`
/// bindings (`Var`) in O(1) stack depth with cycle detection via `active_vars`.
fn Resolver::resolve_const_string_arg(
  self : Resolver,
  expr : @syntax.Expr,
  ctx : EvalCtx,
  expect_msg : String,
) -> Result[String, SemanticError] {
  let mut cur_expr = expr
  let mut cur_ctx = ctx
  while true {
    let (u, u_ctx) = match self.unwrap_syntax_arg(cur_expr, cur_ctx) {
      Ok(pair) => pair
      Err(e) => return Err(e)
    }
    match u.kind {
      Literal(String(s)) | Literal(RawString(s)) => return Ok(s)
      Ident(parts) =>
        match self.resolve_env_lookup(u_ctx.env, parts, u.span) {
          Ok(Some(User(Var(bid, vname, vexpr, Let, venv, _)))) => {
            if u_ctx.active_vars.contains(bid) {
              return Err(
                SemanticError::new(
                  RecursionDetected,
                  "cyclic variable reference detected for `\{vname}`",
                  u.span,
                ),
              )
            }
            match self.step(u.span) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
            let next_vars = u_ctx.active_vars.copy()
            next_vars.push(bid)
            cur_expr = vexpr
            cur_ctx = {
              env: venv,
              active_calls: u_ctx.active_calls,
              active_vars: next_vars,
            }
          }
          Err(e) => return Err(e)
          _ =>
            return Err(SemanticError::new(InvalidArgument, expect_msg, u.span))
        }
      _ => return Err(SemanticError::new(InvalidArgument, expect_msg, u.span))
    }
  }
  Err(SemanticError::new(InvalidArgument, expect_msg, expr.span))
}

///|
/// Parse and validate `from_text [format:csv|json] <text>` into a `RelationKind::Literal`.
fn Resolver::resolve_from_text(
  self : Resolver,
  args : Array[@syntax.Expr],
  named_args : Array[@syntax.NamedArg],
  ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[@rq.Relation, SemanticError] {
  let mut format : FromTextFormat = Csv
  let mut saw_format = false
  for na in named_args {
    if na.name != "format" {
      return Err(
        SemanticError::new(
          UnknownNamedArg,
          "`from_text` does not accept named argument `\{na.name}`",
          na.span,
        ),
      )
    }
    if saw_format {
      return Err(
        SemanticError::new(
          DuplicateNamedArg,
          "duplicate named argument `format` in `from_text`",
          na.span,
        ),
      )
    }
    saw_format = true
    let (fmt_u, _) = match self.unwrap_syntax_arg(na.value, ctx) {
      Ok(pair) => pair
      Err(e) => return Err(e)
    }
    match fmt_u.kind {
      Ident(["csv"]) => format = Csv
      Ident(["json"]) => format = Json
      _ =>
        return Err(
          SemanticError::new(
            InvalidArgument,
            "unsupported `from_text` format; expected `format:csv` or `format:json`",
            fmt_u.span,
          ),
        )
    }
  }
  if args.length() != 1 {
    return Err(
      SemanticError::new(
        InvalidArity,
        "`from_text` expects 1 text argument, got \{args.length()}",
        span,
      ),
    )
  }
  let raw = match
    self.resolve_const_string_arg(
      args[0],
      ctx,
      "`from_text` expects a constant string literal",
    ) {
    Ok(s) => s
    Err(e) => return Err(e)
  }
  match format {
    Csv => self.parse_from_text_csv(raw, span)
    Json => self.parse_from_text_json(raw, span)
  }
}

///|
/// Resolve `from_text` directly into an initial `PipelineState` backed by a `Literal` `TableDecl`.
fn Resolver::resolve_from_text_pipeline(
  self : Resolver,
  args : Array[@syntax.Expr],
  named_args : Array[@syntax.NamedArg],
  ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[PipelineState, SemanticError] {
  let rel = match self.resolve_from_text(args, named_args, ctx, span) {
    Ok(r) => r
    Err(e) => return Err(e)
  }
  let tid = match self.register_table(None, rel, false, span) {
    Ok(t) => t
    Err(e) => return Err(e)
  }
  let (tref, frame, scope) = match self.instantiate_table_ref(tid, None, span) {
    Ok(pair) => pair
    Err(e) => return Err(e)
  }
  Ok({
    transforms: [From(tref)],
    frame,
    scope,
    in_window: false,
    sort_mutated_in_window: false,
    sql_sort: [],
    window_entry_sql_sort: [],
    reset_window_sort_anchor: false,
  })
}

///|
/// Match a piped file-reader stage: `"a.csv" | read_csv`, `"a.parquet" | read_parquet ...`,
/// or `"a.json" | read_json`.
fn Resolver::match_piped_read_file_stage(
  self : Resolver,
  first_stage : @syntax.Expr,
  second_stage : @syntax.Expr,
  ctx : EvalCtx,
) -> Result[(String, Array[@syntax.NamedArg], @syntax.Span)?, SemanticError] {
  let first_u = strip_parens(first_stage)
  match first_u.kind {
    FuncCall(callee, _, _) =>
      match self.is_relation_producer_call(callee, ctx) {
        Ok(true) => return Ok(None)
        Ok(false) => ()
        Err(e) => return Err(e)
      }
    _ => ()
  }
  let u = strip_parens(second_stage)
  match u.kind {
    Ident(parts) =>
      match self.resolve_env_lookup(ctx.env, parts, u.span) {
        Ok(Some(StdTransform("read_csv" | "read_parquet" | "read_json" as tr))) =>
          Ok(Some((tr, [], u.span)))
        Ok(Some(_)) => Ok(None)
        Ok(None) =>
          match lookup_transform_name(parts) {
            Some("read_csv" | "read_parquet" | "read_json" as tr) =>
              Ok(Some((tr, [], u.span)))
            _ => Ok(None)
          }
        Err(e) => Err(e)
      }
    FuncCall(callee, args, named_args) => {
      if !args.is_empty() {
        return Ok(None)
      }
      let callee_u = strip_parens(callee)
      match callee_u.kind {
        Ident(parts) =>
          match self.resolve_env_lookup(ctx.env, parts, callee_u.span) {
            Ok(
              Some(
                StdTransform("read_csv" | "read_parquet" | "read_json" as tr),
              ),
            ) => Ok(Some((tr, named_args, u.span)))
            Ok(Some(_)) => Ok(None)
            Ok(None) =>
              match lookup_transform_name(parts) {
                Some("read_csv" | "read_parquet" | "read_json" as tr) =>
                  Ok(Some((tr, named_args, u.span)))
                _ => Ok(None)
              }
            Err(e) => Err(e)
          }
        _ => Ok(None)
      }
    }
    _ => Ok(None)
  }
}

///|
/// Resolve a constant boolean (or optional null) argument for `read_parquet`
/// named options iteratively in O(1) stack depth.
fn Resolver::resolve_const_bool_option(
  self : Resolver,
  opt_name : String,
  expr : @syntax.Expr,
  allow_null : Bool,
  ctx : EvalCtx,
) -> Result[Bool?, SemanticError] {
  let exp_desc = if allow_null {
    "a boolean literal or `null`"
  } else {
    "a boolean literal (`true` or `false`)"
  }
  let mut cur_expr = expr
  let mut cur_ctx = ctx
  while true {
    let (u, u_ctx) = match self.unwrap_syntax_arg(cur_expr, cur_ctx) {
      Ok(pair) => pair
      Err(e) => return Err(e)
    }
    match u.kind {
      Literal(Bool(b)) => return Ok(Some(b))
      Literal(Null) if allow_null => return Ok(None)
      Ident(parts) =>
        match self.resolve_env_lookup(u_ctx.env, parts, u.span) {
          Ok(Some(User(Var(bid, vname, vexpr, Let, venv, _)))) => {
            if u_ctx.active_vars.contains(bid) {
              return Err(
                SemanticError::new(
                  RecursionDetected,
                  "cyclic variable reference detected for `\{vname}`",
                  u.span,
                ),
              )
            }
            match self.step(u.span) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
            let next_vars = u_ctx.active_vars.copy()
            next_vars.push(bid)
            cur_expr = vexpr
            cur_ctx = {
              env: venv,
              active_calls: u_ctx.active_calls,
              active_vars: next_vars,
            }
          }
          Err(e) => return Err(e)
          _ =>
            return Err(
              SemanticError::new(
                InvalidArgument,
                "`read_parquet` option `\{opt_name}` expects \{exp_desc}",
                u.span,
              ),
            )
        }
      _ =>
        return Err(
          SemanticError::new(
            InvalidArgument,
            "`read_parquet` option `\{opt_name}` expects \{exp_desc}",
            u.span,
          ),
        )
    }
  }
  Err(
    SemanticError::new(
      InvalidArgument,
      "`read_parquet` option `\{opt_name}` expects \{exp_desc}",
      expr.span,
    ),
  )
}

///|
/// Parse and validate `read_csv`, `read_parquet`, or `read_json` into a structured
/// `RelationKind::SString([Expr(BuiltinCall("std.read_*", ...), None)])` with zero
/// raw SQL string concatenation during semantic resolution.
fn Resolver::resolve_read_file(
  self : Resolver,
  tr_name : String,
  args : Array[@syntax.Expr],
  named_args : Array[@syntax.NamedArg],
  ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[@rq.Relation, SemanticError] {
  if args.length() != 1 {
    return Err(
      SemanticError::new(
        InvalidArity,
        "`\{tr_name}` expects 1 positional path argument, got \{args.length()}",
        span,
      ),
    )
  }
  let path = match
    self.resolve_const_string_arg(
      args[0],
      ctx,
      "`\{tr_name}` expects a constant string path literal",
    ) {
    Ok(s) => s
    Err(e) => return Err(e)
  }
  if path.is_empty() {
    return Err(
      SemanticError::new(
        InvalidArgument,
        "`\{tr_name}` path cannot be empty",
        args[0].span,
      ),
    )
  }
  for ch in path {
    if ch == '\u{0}' {
      return Err(
        SemanticError::new(
          InvalidArgument,
          "`\{tr_name}` path cannot contain NUL byte (\\u0000)",
          args[0].span,
        ),
      )
    }
  }
  let path_expr : @rq.Expr = {
    kind: Literal(String(path)),
    span: args[0].span,
  }
  let call_args : Array[@rq.Expr] = if tr_name == "read_parquet" {
    let mut binary_as_string = false
    let mut file_row_number = false
    let mut hive_partitioning : Bool? = None
    let mut union_by_name = false
    let seen : Map[String, Bool] = Map([])
    let has_explicit_opts = !named_args.is_empty()
    for na in named_args {
      if seen.contains(na.name) {
        return Err(
          SemanticError::new(
            DuplicateNamedArg,
            "duplicate named argument `\{na.name}` in `read_parquet`",
            na.span,
          ),
        )
      }
      seen.set(na.name, true)
      match na.name {
        "binary_as_string" =>
          match
            self.resolve_const_bool_option(
              "binary_as_string",
              na.value,
              false,
              ctx,
            ) {
            Ok(Some(b)) => binary_as_string = b
            Ok(None) => ()
            Err(e) => return Err(e)
          }
        "file_row_number" =>
          match
            self.resolve_const_bool_option(
              "file_row_number",
              na.value,
              false,
              ctx,
            ) {
            Ok(Some(b)) => file_row_number = b
            Ok(None) => ()
            Err(e) => return Err(e)
          }
        "hive_partitioning" =>
          match
            self.resolve_const_bool_option(
              "hive_partitioning",
              na.value,
              true,
              ctx,
            ) {
            Ok(opt_b) => hive_partitioning = opt_b
            Err(e) => return Err(e)
          }
        "union_by_name" =>
          match
            self.resolve_const_bool_option(
              "union_by_name",
              na.value,
              false,
              ctx,
            ) {
            Ok(Some(b)) => union_by_name = b
            Ok(None) => ()
            Err(e) => return Err(e)
          }
        other =>
          return Err(
            SemanticError::new(
              UnknownNamedArg,
              "unknown named argument `\{other}` in `read_parquet`",
              na.span,
              hint="valid options are `binary_as_string`, `file_row_number`, `hive_partitioning`, `union_by_name`",
            ),
          )
      }
    }
    let hp_expr : @rq.Expr = match hive_partitioning {
      Some(b) => { kind: Literal(Bool(b)), span, }
      None => { kind: Literal(Null), span, }
    }
    [
      path_expr,
      { kind: Literal(Bool(binary_as_string)), span, },
      { kind: Literal(Bool(file_row_number)), span, },
      hp_expr,
      { kind: Literal(Bool(union_by_name)), span, },
      { kind: Literal(Bool(has_explicit_opts)), span, },
    ]
  } else {
    match reject_named_args(tr_name, named_args) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
    [path_expr]
  }
  let call_expr : @rq.Expr = {
    kind: BuiltinCall("std." + tr_name, call_args),
    span,
  }
  Ok({ kind: SString([Expr(call_expr, None)]), columns: [Wildcard], span, })
}

///|
fn Resolver::resolve_read_file_pipeline(
  self : Resolver,
  tr_name : String,
  args : Array[@syntax.Expr],
  named_args : Array[@syntax.NamedArg],
  ctx : EvalCtx,
  span : @syntax.Span,
) -> Result[PipelineState, SemanticError] {
  let rel = match self.resolve_read_file(tr_name, args, named_args, ctx, span) {
    Ok(r) => r
    Err(e) => return Err(e)
  }
  let tid = match self.register_table(None, rel, true, span) {
    Ok(t) => t
    Err(e) => return Err(e)
  }
  let (tref, frame, scope) = match self.instantiate_table_ref(tid, None, span) {
    Ok(pair) => pair
    Err(e) => return Err(e)
  }
  Ok({
    transforms: [From(tref)],
    frame,
    scope,
    in_window: false,
    sort_mutated_in_window: false,
    sql_sort: [],
    window_entry_sql_sort: [],
    reset_window_sort_anchor: false,
  })
}

///|
/// Skip consecutive empty line breaks (`\r\n`, `\n`, or standalone `\r`) starting
/// at `start`, charging `self.step` for each skipped line to guard against DoS.
fn Resolver::skip_csv_empty_lines(
  self : Resolver,
  chars : Array[Char],
  start : Int32,
  span : @syntax.Span,
) -> Result[Int32, SemanticError] {
  let n = chars.length()
  let mut pos = start
  while pos < n {
    if chars[pos] == '\n' {
      match self.step(span) {
        Ok(_) => ()
        Err(e) => return Err(e)
      }
      pos += 1
    } else if chars[pos] == '\r' {
      match self.step(span) {
        Ok(_) => ()
        Err(e) => return Err(e)
      }
      if pos + 1 < n && chars[pos + 1] == '\n' {
        pos += 2
      } else {
        pos += 1
      }
    } else {
      break
    }
  }
  Ok(pos)
}

///|
/// Parse a single RFC 4180 CSV field starting at `start`, returning `(value, next_pos)`.
/// Recognizes `\r\n`, `\n`, and standalone `\r` as record delimiters outside quotes
/// while preserving all characters (including `\r` and `\n`) verbatim inside quotes.
fn parse_csv_field(
  chars : Array[Char],
  start : Int32,
  span : @syntax.Span,
) -> Result[(String, Int32), SemanticError] {
  let n = chars.length()
  if start < n && chars[start] == '"' {
    let sb = StringBuilder()
    let mut i = start + 1
    let mut closed = false
    while i < n {
      let ch = chars[i]
      if ch == '"' {
        if i + 1 < n && chars[i + 1] == '"' {
          sb.write_char('"')
          i += 2
        } else {
          closed = true
          i += 1
          break
        }
      } else {
        sb.write_char(ch)
        i += 1
      }
    }
    if !closed {
      return Err(
        SemanticError::new(
          InvalidInlineTable,
          "unterminated quoted field in CSV `from_text`",
          span,
        ),
      )
    }
    if i < n {
      let at_delim = chars[i] == ',' || chars[i] == '\n' || chars[i] == '\r'
      if !at_delim {
        return Err(
          SemanticError::new(
            InvalidInlineTable,
            "unexpected character after closing quote in CSV `from_text`",
            span,
          ),
        )
      }
    }
    Ok((sb.to_string(), i))
  } else {
    let sb = StringBuilder()
    let mut i = start
    while i < n {
      let ch = chars[i]
      if ch == ',' || ch == '\n' || ch == '\r' {
        break
      }
      if ch == '"' {
        return Err(
          SemanticError::new(
            InvalidInlineTable,
            "unexpected quote inside unquoted CSV field in `from_text`",
            span,
          ),
        )
      }
      sb.write_char(ch)
      i += 1
    }
    Ok((sb.to_string(), i))
  }
}

///|
/// Parse one RFC 4180 CSV record starting at `start`, returning `(fields, next_pos)`.
fn Resolver::parse_csv_record(
  self : Resolver,
  chars : Array[Char],
  start : Int32,
  span : @syntax.Span,
) -> Result[(Array[String], Int32), SemanticError] {
  match self.step(span) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let n = chars.length()
  let fields : Array[String] = []
  let mut pos = start
  while true {
    match self.step(span) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
    let (val, next_pos) = match parse_csv_field(chars, pos, span) {
      Ok(pair) => pair
      Err(e) => return Err(e)
    }
    fields.push(val)
    pos = next_pos
    if pos < n && chars[pos] == ',' {
      pos += 1
    } else {
      break
    }
  }
  if pos < n {
    if chars[pos] == '\r' {
      if pos + 1 < n && chars[pos + 1] == '\n' {
        pos += 2
      } else {
        pos += 1
      }
    } else if chars[pos] == '\n' {
      pos += 1
    }
  }
  Ok((fields, pos))
}

///|
/// Parse RFC 4180 CSV text for `from_text format:csv` into a `RelationKind::Literal`.
fn Resolver::parse_from_text_csv(
  self : Resolver,
  raw : String,
  span : @syntax.Span,
) -> Result[@rq.Relation, SemanticError] {
  let chars : Array[Char] = []
  for ch in raw {
    chars.push(ch)
  }
  let n = chars.length()
  let mut pos : Int32 = 0
  // Strip a single leading UTF-8 BOM (`\u{FEFF}`) if present.
  if pos < n && chars[pos] == '\u{FEFF}' {
    pos += 1
  }
  // Skip leading empty lines (`\n` / `\r\n` / `\r`) so triple-quoted multiline CSV
  // strings such as `"""\na,b\n1,2\n"""` parse cleanly.
  pos = match self.skip_csv_empty_lines(chars, pos, span) {
    Ok(p) => p
    Err(e) => return Err(e)
  }
  if pos >= n {
    return Err(
      SemanticError::new(
        InvalidInlineTable,
        "CSV input for `from_text` is empty",
        span,
      ),
    )
  }
  let (header, after_header) = match self.parse_csv_record(chars, pos, span) {
    Ok(pair) => pair
    Err(e) => return Err(e)
  }
  pos = after_header
  if header.is_empty() {
    return Err(
      SemanticError::new(
        InvalidInlineTable,
        "CSV header for `from_text` cannot be empty",
        span,
      ),
    )
  }
  let col_names : Array[String] = []
  let seen_cols : Map[String, Bool] = Map([])
  for cname in header {
    if cname.is_empty() {
      return Err(
        SemanticError::new(
          InvalidInlineTable,
          "CSV header in `from_text` contains an empty column name",
          span,
        ),
      )
    }
    if seen_cols.contains(cname) {
      return Err(
        SemanticError::new(
          DuplicateColumn,
          "duplicate column `\{cname}` in `from_text` CSV header",
          span,
        ),
      )
    }
    seen_cols.set(cname, true)
    col_names.push(cname)
  }
  let lowered_rows : Array[Array[@rq.Expr]] = []
  let mut row_num : Int32 = 1
  while pos < n {
    pos = match self.skip_csv_empty_lines(chars, pos, span) {
      Ok(p) => p
      Err(e) => return Err(e)
    }
    if pos >= n {
      break
    }
    let (fields, next_pos) = match self.parse_csv_record(chars, pos, span) {
      Ok(pair) => pair
      Err(e) => return Err(e)
    }
    pos = next_pos
    if fields.length() != col_names.length() {
      return Err(
        SemanticError::new(
          InvalidInlineTable,
          "CSV row \{row_num} has \{fields.length()} column(s), expected \{col_names.length()}",
          span,
        ),
      )
    }
    let row_exprs : Array[@rq.Expr] = []
    for cell in fields {
      row_exprs.push({ kind: Literal(String(cell)), span, })
    }
    lowered_rows.push(row_exprs)
    row_num += 1
  }
  let rel_cols : Array[@rq.RelationColumn] = []
  for cname in col_names {
    rel_cols.push(Single(Some(cname)))
  }
  Ok({ kind: Literal(col_names, lowered_rows), columns: rel_cols, span, })
}

///|
/// Parse an unsigned decimal string within `0..=Int64::MAX`.
fn parse_decimal_nonneg_int64(s : String) -> Int64? {
  if s.is_empty() {
    return None
  }
  let mut acc : Int64 = 0
  for ch in s {
    if ch < '0' || ch > '9' {
      return None
    }
    let digit : Int64 = (ch.to_int() - '0'.to_int()).to_int64()
    if acc > (9223372036854775807L - digit) / 10L {
      return None
    }
    acc = acc * 10L + digit
  }
  Some(acc)
}

///|
/// Strip a leading `'-'` from a non-empty negative numeric string.
fn strip_leading_minus(s : String) -> String {
  let sb = StringBuilder()
  let mut skipped = false
  for ch in s {
    if !skipped && ch == '-' {
      skipped = true
    } else {
      sb.write_char(ch)
    }
  }
  sb.to_string()
}

///|
/// Lower a JSON scalar value into an `@rq.Expr`, preserving exact `Int64` vs `Float`
/// semantics via `preserve_number_repr=true` and degrading negatives to `Unary(Neg, _)`
/// and nested arrays/objects or out-of-range numbers to `Null`.
fn json_value_to_rq_expr(val : Json, span : @syntax.Span) -> @rq.Expr {
  match val {
    Json::Null => { kind: Literal(Null), span, }
    Json::True => { kind: Literal(Bool(true)), span, }
    Json::False => { kind: Literal(Bool(false)), span, }
    Json::String(s) => { kind: Literal(String(s)), span, }
    Json::Array(_) | Json::Object(_) => { kind: Literal(Null), span, }
    Json::Number(d, repr=repr_opt) =>
      match repr_opt {
        Some(raw_num) => {
          let mut is_float_repr = false
          for ch in raw_num {
            if ch == '.' || ch == 'e' || ch == 'E' {
              is_float_repr = true
              break
            }
          }
          if !is_float_repr && raw_num != "-0" {
            let is_neg = raw_num.has_prefix("-")
            if is_neg {
              let abs_str = strip_leading_minus(raw_num)
              if abs_str == "9223372036854775808" ||
                parse_decimal_nonneg_int64(abs_str) is Some(_) {
                {
                  kind: Unary(Neg, { kind: Literal(Int(abs_str)), span, }),
                  span,
                }
              } else {
                { kind: Literal(Null), span, }
              }
            } else if parse_decimal_nonneg_int64(raw_num) is Some(_) {
              { kind: Literal(Int(raw_num)), span, }
            } else {
              { kind: Literal(Null), span, }
            }
          } else if d.is_nan() || d.is_inf() {
            { kind: Literal(Null), span, }
          } else if raw_num == "-0" {
            { kind: Unary(Neg, { kind: Literal(Float("0.0")), span, }), span, }
          } else if raw_num.has_prefix("-") {
            let abs_str = strip_leading_minus(raw_num)
            {
              kind: Unary(Neg, { kind: Literal(Float(abs_str)), span, }),
              span,
            }
          } else {
            { kind: Literal(Float(raw_num)), span, }
          }
        }
        None =>
          if d.is_nan() || d.is_inf() {
            { kind: Literal(Null), span, }
          } else {
            let s = d.to_string()
            if s.has_prefix("-") {
              let abs_str = strip_leading_minus(s)
              {
                kind: Unary(Neg, { kind: Literal(Float(abs_str)), span, }),
                span,
              }
            } else {
              { kind: Literal(Float(s)), span, }
            }
          }
      }
  }
}

///|
/// Verify that JSON container nesting in `raw` does not exceed `max_depth`
/// (complementing `@json.parse`'s built-in 128-level guard when callers specify
/// a tighter `CompileLimits::parse.max_parse_depth`).
fn check_json_raw_depth(
  raw : String,
  max_depth : Int32,
  span : @syntax.Span,
) -> Result[Unit, SemanticError] {
  let mut depth : Int32 = 0
  let mut in_string = false
  let mut escaped = false
  for ch in raw {
    if in_string {
      if escaped {
        escaped = false
      } else if ch == '\\' {
        escaped = true
      } else if ch == '"' {
        in_string = false
      }
    } else if ch == '"' {
      in_string = true
    } else if ch == '{' || ch == '[' {
      depth += 1
      if depth > max_depth {
        return Err(
          SemanticError::new(
            InvalidInlineTable,
            "JSON nesting depth in `from_text` exceeds limit of \{max_depth}",
            span,
          ),
        )
      }
    } else if (ch == '}' || ch == ']') && depth > 0 {
      depth -= 1
    }
  }
  Ok(())
}

///|
/// Parse JSON text for `from_text format:json` supporting both:
/// 1. Non-empty array of objects (`[{"a": 1, "b": "x"}, ...]`), columns sorted lexicographically;
/// 2. Columnar object (`{"columns": ["a", "b"], "data": [[1, "x"], ...]}`), allowing empty `data`.
fn Resolver::parse_from_text_json(
  self : Resolver,
  raw : String,
  span : @syntax.Span,
) -> Result[@rq.Relation, SemanticError] {
  let max_depth = if self.limits.parse.max_parse_depth < 1 {
    1
  } else {
    self.limits.parse.max_parse_depth
  }
  match check_json_raw_depth(raw, max_depth, span) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let parsed : Json = @json.parse(raw[:], preserve_number_repr=true) catch {
    err =>
      return Err(
        SemanticError::new(
          InvalidInlineTable,
          "invalid JSON in `from_text`: \{err}",
          span,
        ),
      )
  }
  match parsed {
    Json::Array(items) => {
      if items.is_empty() {
        return Err(
          SemanticError::new(
            InvalidInlineTable,
            "JSON array for `from_text` cannot be empty",
            span,
          ),
        )
      }
      let first_obj = match items[0] {
        Json::Object(obj) => obj
        _ =>
          return Err(
            SemanticError::new(
              InvalidInlineTable,
              "JSON array element 0 in `from_text` must be an object",
              span,
            ),
          )
      }
      let col_names : Array[String] = []
      for k, _ in first_obj {
        match self.step(span) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
        if k.is_empty() {
          return Err(
            SemanticError::new(
              InvalidInlineTable,
              "JSON object in `from_text` contains an empty column name",
              span,
            ),
          )
        }
        col_names.push(k)
      }
      if col_names.is_empty() {
        return Err(
          SemanticError::new(
            InvalidInlineTable,
            "JSON object in `from_text` must have at least one column",
            span,
          ),
        )
      }
      // Standard lexicographical order (NOT MoonBit's shortlex `String::compare`).
      col_names.sort_by(fn(a, b) { a[:].lexical_compare(b[:]) })
      let lowered_rows : Array[Array[@rq.Expr]] = []
      for row_idx in 0..<items.length() {
        match self.step(span) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
        let obj = match items[row_idx] {
          Json::Object(o) => o
          _ =>
            return Err(
              SemanticError::new(
                InvalidInlineTable,
                "JSON array element \{row_idx} in `from_text` must be an object",
                span,
              ),
            )
        }
        let row_vals : Array[@rq.Expr] = []
        for cname in col_names {
          match self.step(span) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
          match obj.get(cname) {
            Some(v) => row_vals.push(json_value_to_rq_expr(v, span))
            None => row_vals.push({ kind: Literal(Null), span, })
          }
        }
        lowered_rows.push(row_vals)
      }
      let rel_cols : Array[@rq.RelationColumn] = []
      for cname in col_names {
        rel_cols.push(Single(Some(cname)))
      }
      Ok({ kind: Literal(col_names, lowered_rows), columns: rel_cols, span, })
    }
    Json::Object(root_obj) => {
      let cols_json = match root_obj.get("columns") {
        Some(Json::Array(arr)) => arr
        _ =>
          return Err(
            SemanticError::new(
              InvalidInlineTable,
              "JSON object for `from_text` must contain a `columns` array",
              span,
            ),
          )
      }
      let data_json = match root_obj.get("data") {
        Some(Json::Array(arr)) => arr
        _ =>
          return Err(
            SemanticError::new(
              InvalidInlineTable,
              "JSON object for `from_text` must contain a `data` array",
              span,
            ),
          )
      }
      if cols_json.is_empty() {
        return Err(
          SemanticError::new(
            InvalidInlineTable,
            "JSON `columns` array in `from_text` cannot be empty",
            span,
          ),
        )
      }
      let col_names : Array[String] = []
      let seen_cols : Map[String, Bool] = Map([])
      for item in cols_json {
        match self.step(span) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
        let cname = match item {
          Json::String(s) => s
          _ =>
            return Err(
              SemanticError::new(
                InvalidInlineTable,
                "JSON `columns` entries in `from_text` must be strings",
                span,
              ),
            )
        }
        if cname.is_empty() {
          return Err(
            SemanticError::new(
              InvalidInlineTable,
              "JSON `columns` in `from_text` contains an empty column name",
              span,
            ),
          )
        }
        if seen_cols.contains(cname) {
          return Err(
            SemanticError::new(
              DuplicateColumn,
              "duplicate column `\{cname}` in `from_text` JSON `columns`",
              span,
            ),
          )
        }
        seen_cols.set(cname, true)
        col_names.push(cname)
      }
      let lowered_rows : Array[Array[@rq.Expr]] = []
      for row_idx in 0..<data_json.length() {
        match self.step(span) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
        let cells = match data_json[row_idx] {
          Json::Array(arr) => arr
          _ =>
            return Err(
              SemanticError::new(
                InvalidInlineTable,
                "JSON `data` row \{row_idx} in `from_text` must be an array",
                span,
              ),
            )
        }
        if cells.length() != col_names.length() {
          return Err(
            SemanticError::new(
              InvalidInlineTable,
              "JSON `data` row \{row_idx} has \{cells.length()} value(s), expected \{col_names.length()}",
              span,
            ),
          )
        }
        let row_vals : Array[@rq.Expr] = []
        for cell in cells {
          match self.step(span) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
          row_vals.push(json_value_to_rq_expr(cell, span))
        }
        lowered_rows.push(row_vals)
      }
      let rel_cols : Array[@rq.RelationColumn] = []
      for cname in col_names {
        rel_cols.push(Single(Some(cname)))
      }
      Ok({ kind: Literal(col_names, lowered_rows), columns: rel_cols, span, })
    }
    _ =>
      Err(
        SemanticError::new(
          InvalidInlineTable,
          "JSON input for `from_text` must be an array of objects or a `{columns, data}` object",
          span,
        ),
      )
  }
}
