///|
/// Validated structured representation of a `std.read_csv`, `std.read_parquet`,
/// or `std.read_json` relation encoded inside `RelationKind::SString`.
#derive(Eq, Debug)
pub(all) struct ReadFileSpec {
  reader : String
  path : String
  binary_as_string : Bool
  file_row_number : Bool
  hive_partitioning : Bool?
  union_by_name : Bool
  has_explicit_opts : Bool
  span : @syntax.Span
}

///|
/// Live SQL execution dependency for a `std.rank` or `std.rank_dense` compute
/// whose operand reaches one or more nested window computes that execute in a
/// preceding CTE stage.
#derive(Eq, Debug)
pub(all) struct RankExecutionDep {
  table_id : Int32?
  rank_cid : Int32
  rank_name : String?
  rank_fn : String
  dependency_cids : Array[Int32]
  has_opaque_sstring : Bool
  params : Array[String]
  span : @syntax.Span
}

///|
fn string_contains_nul(s : String) -> Bool {
  for ch in s {
    if ch == '\u{0}' {
      return true
    }
  }
  false
}

///|
fn validate_read_file_path(arg : Expr) -> String? {
  match arg.kind {
    Literal(String(path)) | Literal(RawString(path)) =>
      if path.is_empty() || string_contains_nul(path) {
        None
      } else {
        Some(path)
      }
    _ => None
  }
}

///|
/// Strictly recognize and validate a structured `std.read_csv` / `std.read_parquet`
/// / `std.read_json` relation encoded inside `RelationKind::SString`.
/// Returns `None` for arbitrary raw `s"..."` SQL or malformed hand-constructed IR.
pub fn parse_read_file_sstring(parts : Array[InterpolatePart]) -> ReadFileSpec? {
  match parts {
    [
      Expr(
        {
          kind: BuiltinCall(
            "std.read_csv"
            | "std.read_parquet"
            | "std.read_json" as name,
            args,
          ),
          span,
        },
        None,
      ),
    ] =>
      if name == "std.read_parquet" {
        match args {
          [path_arg] =>
            match validate_read_file_path(path_arg) {
              Some(path) =>
                Some({
                  reader: name,
                  path,
                  binary_as_string: false,
                  file_row_number: false,
                  hive_partitioning: None,
                  union_by_name: false,
                  has_explicit_opts: false,
                  span,
                })
              None => None
            }
          [path_arg, b_arg, f_arg, h_arg, u_arg] => {
            let path = match validate_read_file_path(path_arg) {
              Some(p) => p
              None => return None
            }
            let b = match b_arg.kind {
              Literal(Bool(v)) => v
              _ => return None
            }
            let f = match f_arg.kind {
              Literal(Bool(v)) => v
              _ => return None
            }
            let h : Bool? = match h_arg.kind {
              Literal(Bool(v)) => Some(v)
              Literal(Null) => None
              _ => return None
            }
            let u = match u_arg.kind {
              Literal(Bool(v)) => v
              _ => return None
            }
            let explicit = b || f || h is Some(_) || u
            Some({
              reader: name,
              path,
              binary_as_string: b,
              file_row_number: f,
              hive_partitioning: h,
              union_by_name: u,
              has_explicit_opts: explicit,
              span,
            })
          }
          [path_arg, b_arg, f_arg, h_arg, u_arg, exp_arg] => {
            let path = match validate_read_file_path(path_arg) {
              Some(p) => p
              None => return None
            }
            let b = match b_arg.kind {
              Literal(Bool(v)) => v
              _ => return None
            }
            let f = match f_arg.kind {
              Literal(Bool(v)) => v
              _ => return None
            }
            let h : Bool? = match h_arg.kind {
              Literal(Bool(v)) => Some(v)
              Literal(Null) => None
              _ => return None
            }
            let u = match u_arg.kind {
              Literal(Bool(v)) => v
              _ => return None
            }
            let explicit = match exp_arg.kind {
              Literal(Bool(v)) => v
              _ => return None
            }
            let has_non_default = b || f || h is Some(_) || u
            if !explicit && has_non_default {
              return None
            }
            Some({
              reader: name,
              path,
              binary_as_string: b,
              file_row_number: f,
              hive_partitioning: h,
              union_by_name: u,
              has_explicit_opts: explicit,
              span,
            })
          }
          _ => None
        }
      } else {
        match args {
          [path_arg] =>
            match validate_read_file_path(path_arg) {
              Some(path) =>
                Some({
                  reader: name,
                  path,
                  binary_as_string: false,
                  file_row_number: false,
                  hive_partitioning: None,
                  union_by_name: false,
                  has_explicit_opts: false,
                  span,
                })
              None => None
            }
          _ => None
        }
      }
    _ => None
  }
}

///|
fn to_ascii_lower(s : String) -> String {
  let sb = StringBuilder()
  for ch in s {
    let c = ch.to_int()
    if c >= 65 && c <= 90 {
      sb.write_char((c + 32).unsafe_to_char())
    } else {
      sb.write_char(ch)
    }
  }
  sb.to_string()
}

///|
fn hex_nibble(ch : Char) -> Int32? {
  let c = ch.to_int()
  if c >= 48 && c <= 57 {
    Some(c - 48)
  } else if c >= 65 && c <= 70 {
    Some(c - 55)
  } else if c >= 97 && c <= 102 {
    Some(c - 87)
  } else {
    None
  }
}

///|
/// Percent-decode ASCII `%XX` sequences in a URI query parameter name and
/// fold ASCII letters to lowercase for credential-key matching.
fn decode_uri_query_key_lower(raw_key : String) -> String {
  let chars : Array[Char] = []
  for ch in raw_key {
    chars.push(ch)
  }
  let n = chars.length()
  let sb = StringBuilder()
  let mut i = 0
  while i < n {
    if chars[i] == '%' && i + 2 < n {
      match (hex_nibble(chars[i + 1]), hex_nibble(chars[i + 2])) {
        (Some(hi), Some(lo)) => {
          let byte = (hi << 4) | lo
          if byte >= 0x20 && byte <= 0x7E {
            let folded = if byte >= 65 && byte <= 90 { byte + 32 } else { byte }
            sb.write_char(folded.unsafe_to_char())
            i += 3
            continue
          }
        }
        _ => ()
      }
    }
    let c = chars[i].to_int()
    if c >= 65 && c <= 90 {
      sb.write_char((c + 32).unsafe_to_char())
    } else {
      sb.write_char(chars[i])
    }
    i += 1
  }
  sb.to_string()
}

///|
fn is_sensitive_query_param(name : String) -> Bool {
  match decode_uri_query_key_lower(name) {
    "token"
    | "access_token"
    | "id_token"
    | "refresh_token"
    | "session_token"
    | "auth"
    | "authorization"
    | "bearer"
    | "jwt"
    | "sig"
    | "signature"
    | "secret"
    | "client_secret"
    | "password"
    | "passwd"
    | "pwd"
    | "key"
    | "apikey"
    | "api_key"
    | "private_key"
    | "privatekey"
    | "credential"
    | "credentials"
    | "sas"
    | "sastoken"
    | "sas_token"
    | "sharedaccesssignature"
    | "x-amz-signature"
    | "x-amz-credential"
    | "x-amz-security-token"
    | "awsaccesskeyid"
    | "x-goog-signature"
    | "x-goog-credential"
    | "x-goog-security-token"
    | "googleaccessid"
    | "security-token"
    | "security_token"
    | "x-oss-signature"
    | "x-oss-credential"
    | "x-oss-security-token"
    | "ossaccesskeyid"
    | "x-cos-signature"
    | "x-cos-credential"
    | "x-cos-security-token"
    | "q-ak"
    | "q-signature"
    | "q-sign-algorithm"
    | "q-key-time" => true
    _ => false
  }
}

///|
/// Redact embedded URI userinfo (`scheme://user:pass@host/...` -> `scheme://***@host/...`)
/// and sensitive query string credentials (including percent-encoded parameter names
/// such as `?%61ccess_token=...` and AWS/GCS/Azure/OSS signed URL fields).
/// Returns `(redacted_path, was_redacted)`. Local file paths without `scheme://`
/// are returned unchanged.
pub fn redact_uri_credentials(raw_path : String) -> (String, Bool) {
  let chars : Array[Char] = []
  for ch in raw_path {
    chars.push(ch)
  }
  let n = chars.length()
  let mut redacted = false

  // 1. Find `://` scheme delimiter
  let mut scheme_end = -1
  let mut i = 0
  while i + 2 < n {
    if chars[i] == ':' && chars[i + 1] == '/' && chars[i + 2] == '/' {
      if i > 0 {
        scheme_end = i + 3
      }
      break
    }
    if chars[i] == '/' || chars[i] == '?' || chars[i] == '#' {
      break
    }
    i += 1
  }

  // Build step 1 (userinfo redacted if present inside URI authority)
  let after_userinfo : Array[Char] = []
  if scheme_end >= 0 {
    let mut auth_end = n
    let mut last_at = -1
    let mut j = scheme_end
    while j < n {
      let c = chars[j]
      if c == '/' || c == '?' || c == '#' {
        auth_end = j
        break
      }
      if c == '@' {
        last_at = j
      }
      j += 1
    }
    if last_at >= scheme_end && last_at < auth_end {
      redacted = true
      for k in 0..<scheme_end {
        after_userinfo.push(chars[k])
      }
      after_userinfo.push('*')
      after_userinfo.push('*')
      after_userinfo.push('*')
      for k in last_at..<n {
        after_userinfo.push(chars[k])
      }
    } else {
      for c in chars {
        after_userinfo.push(c)
      }
    }
  } else {
    for c in chars {
      after_userinfo.push(c)
    }
  }

  // 2. Redact sensitive query parameter values if `?` appears in a URI (`scheme_end >= 0`)
  let m = after_userinfo.length()
  let mut q_pos = -1
  if scheme_end >= 0 {
    for idx in 0..<m {
      if after_userinfo[idx] == '?' {
        q_pos = idx
        break
      }
      if after_userinfo[idx] == '#' {
        break
      }
    }
  }
  if q_pos < 0 {
    if !redacted {
      return (raw_path, false)
    }
    let sb = StringBuilder()
    for c in after_userinfo {
      sb.write_char(c)
    }
    return (sb.to_string(), true)
  }

  let mut hash_pos = m
  for idx in (q_pos + 1)..<m {
    if after_userinfo[idx] == '#' {
      hash_pos = idx
      break
    }
  }

  let sb = StringBuilder()
  for idx in 0..<=q_pos {
    sb.write_char(after_userinfo[idx])
  }
  let mut cur = q_pos + 1
  let mut first_param = true
  while cur < hash_pos {
    let mut amp = cur
    while amp < hash_pos && after_userinfo[amp] != '&' {
      amp += 1
    }
    if !first_param {
      sb.write_char('&')
    }
    first_param = false
    let mut eq = cur
    while eq < amp && after_userinfo[eq] != '=' {
      eq += 1
    }
    let key_sb = StringBuilder()
    for k in cur..<eq {
      key_sb.write_char(after_userinfo[k])
    }
    let key_str = key_sb.to_string()
    if eq < amp && is_sensitive_query_param(key_str) {
      redacted = true
      sb.write_string(key_str)
      sb.write_string("=***")
    } else {
      for k in cur..<amp {
        sb.write_char(after_userinfo[k])
      }
    }
    cur = amp + 1
  }
  for idx in hash_pos..<m {
    sb.write_char(after_userinfo[idx])
  }
  (sb.to_string(), redacted)
}

///|
fn rank_validation_arg_rq(comp : Compute) -> (String, Expr)? {
  match (comp.window, comp.expr.kind) {
    (
      Some(_),
      BuiltinCall(
        "std.rank"
        | "std.rank_dense"
        | "std.row_number" as name,
        [arg],
      ),
    ) => Some((name, arg))
    _ => None
  }
}

///|
fn collect_expr_cids_iter(
  root : Expr,
  refs : Array[Int32],
  seen : Map[Int32, Bool],
) -> Unit {
  let stack : Array[Expr] = [root]
  while !stack.is_empty() {
    match stack.pop() {
      None => break
      Some(expr) =>
        match expr.kind {
          ColumnRef(cid) =>
            if !seen.contains(cid) {
              seen.set(cid, true)
              refs.push(cid)
            }
          Literal(_) | Param(_) => ()
          Unary(_, inner) | Cast(inner, _) => stack.push(inner)
          Binary(_, lhs, rhs) => {
            stack.push(rhs)
            stack.push(lhs)
          }
          BuiltinCall(_, args) | Array(args) => {
            let mut idx = args.length() - 1
            while idx >= 0 {
              stack.push(args[idx])
              idx -= 1
            }
          }
          Case(branches, default_opt) => {
            if default_opt is Some(d) {
              stack.push(d)
            }
            let mut idx = branches.length() - 1
            while idx >= 0 {
              let (cond, val) = branches[idx]
              stack.push(val)
              stack.push(cond)
              idx -= 1
            }
          }
          SString(parts) | FString(parts) => {
            let mut idx = parts.length() - 1
            while idx >= 0 {
              if parts[idx] is Expr(e, _) {
                stack.push(e)
              }
              idx -= 1
            }
          }
          Range(start_opt, end_opt) => {
            if end_opt is Some(e) {
              stack.push(e)
            }
            if start_opt is Some(s) {
              stack.push(s)
            }
          }
        }
    }
  }
}

///|
fn collect_expr_sstring_and_params(
  root : Expr,
  params : Array[String],
  seen_params : Map[String, Bool],
) -> Bool {
  let mut has_sstring = false
  let stack : Array[Expr] = [root]
  while !stack.is_empty() {
    match stack.pop() {
      None => break
      Some(expr) =>
        match expr.kind {
          ColumnRef(_) | Literal(_) => ()
          Param(p) =>
            if !seen_params.contains(p) {
              seen_params.set(p, true)
              params.push(p)
            }
          Unary(_, inner) | Cast(inner, _) => stack.push(inner)
          Binary(_, lhs, rhs) => {
            stack.push(rhs)
            stack.push(lhs)
          }
          BuiltinCall(_, args) | Array(args) => {
            let mut idx = args.length() - 1
            while idx >= 0 {
              stack.push(args[idx])
              idx -= 1
            }
          }
          Case(branches, default_opt) => {
            if default_opt is Some(d) {
              stack.push(d)
            }
            let mut idx = branches.length() - 1
            while idx >= 0 {
              let (cond, val) = branches[idx]
              stack.push(val)
              stack.push(cond)
              idx -= 1
            }
          }
          SString(parts) => {
            has_sstring = true
            let mut idx = parts.length() - 1
            while idx >= 0 {
              if parts[idx] is Expr(e, _) {
                stack.push(e)
              }
              idx -= 1
            }
          }
          FString(parts) => {
            let mut idx = parts.length() - 1
            while idx >= 0 {
              if parts[idx] is Expr(e, _) {
                stack.push(e)
              }
              idx -= 1
            }
          }
          Range(start_opt, end_opt) => {
            if end_opt is Some(e) {
              stack.push(e)
            }
            if start_opt is Some(s) {
              stack.push(s)
            }
          }
        }
    }
  }
  has_sstring
}

///|
fn collect_compute_cids_rq(
  comp : Compute,
  refs : Array[Int32],
  seen : Map[Int32, Bool],
) -> Unit {
  if rank_validation_arg_rq(comp) is None {
    collect_expr_cids_iter(comp.expr, refs, seen)
  }
  if comp.window is Some(win) {
    for cid in win.partition {
      if !seen.contains(cid) {
        seen.set(cid, true)
        refs.push(cid)
      }
    }
    for sort in win.sort {
      if !seen.contains(sort.column) {
        seen.set(sort.column, true)
        refs.push(sort.column)
      }
    }
    if win.frame is Some(frame) {
      if frame.start is Some(s) {
        collect_expr_cids_iter(s, refs, seen)
      }
      if frame.end is Some(e) {
        collect_expr_cids_iter(e, refs, seen)
      }
    }
  }
}

///|
fn collect_compute_closure_rq(
  initial_refs : Array[Int32],
  computes : Map[Int32, Compute],
) -> Map[Int32, Bool] {
  let found : Map[Int32, Bool] = Map([])
  let queue : Array[Int32] = initial_refs.copy()
  let mut qi = 0
  while qi < queue.length() {
    let cid = queue[qi]
    qi += 1
    if !found.contains(cid) && computes.get(cid) is Some(comp) {
      found.set(cid, true)
      collect_compute_cids_rq(comp, queue, Map([]))
    }
  }
  found
}

///|
/// Parse an unsigned 64-bit integer literal supporting `_` separators and
/// `0x`/`0b`/`0o`/decimal radices with signed 64-bit overflow checking.
/// Shared between RQ pipeline analysis and SQL expression lowering.
pub fn parse_uint64_literal(raw : String) -> Int64? {
  let chars : Array[Char] = []
  for ch in raw {
    if ch != '_' {
      chars.push(ch)
    }
  }
  if chars.is_empty() {
    return None
  }
  let mut base : Int64 = 10L
  let mut start : Int32 = 0
  if chars.length() >= 2 && chars[0] == '0' {
    match chars[1] {
      'x' | 'X' => {
        base = 16L
        start = 2
      }
      'b' | 'B' => {
        base = 2L
        start = 2
      }
      'o' | 'O' => {
        base = 8L
        start = 2
      }
      _ => ()
    }
  }
  if start >= chars.length() {
    return None
  }
  let mut acc : Int64 = 0L
  for i in start..<chars.length() {
    let ch = chars[i]
    let digit : Int64 = if ch >= '0' && ch <= '9' {
      (ch.to_int() - '0'.to_int()).to_int64()
    } else if ch >= 'a' && ch <= 'f' {
      (ch.to_int() - 'a'.to_int() + 10).to_int64()
    } else if ch >= 'A' && ch <= 'F' {
      (ch.to_int() - 'A'.to_int() + 10).to_int64()
    } else {
      return None
    }
    if digit >= base {
      return None
    }
    if acc > (9223372036854775807L - digit) / base {
      return None
    }
    acc = acc * base + digit
  }
  Some(acc)
}

///|
/// Evaluate an RQ expression as a static signed 64-bit integer (`_`, `0x`/`0b`/`0o`,
/// decimal, unary `+`/`-`, and `Int64::MIN` boundary).
/// Shared between RQ pipeline analysis and SQL expression lowering.
pub fn eval_const_int64(expr : Expr) -> Int64? {
  match expr.kind {
    Literal(Int(raw)) => parse_uint64_literal(raw)
    Unary(Pos, inner) => eval_const_int64(inner)
    Unary(Neg, inner) =>
      match inner.kind {
        Literal(Int(raw)) => {
          let sb = StringBuilder()
          for ch in raw {
            if ch != '_' {
              sb.write_char(ch)
            }
          }
          if sb.to_string() == "9223372036854775808" {
            return Some(-9223372036854775808L)
          }
          match parse_uint64_literal(raw) {
            Some(v) => Some(-v)
            None => None
          }
        }
        _ =>
          match eval_const_int64(inner) {
            Some(v) => if v == -9223372036854775808L { None } else { Some(-v) }
            None => None
          }
      }
    _ => None
  }
}

///|
fn take_is_noop_rq(take : Take) -> Bool {
  match (take.range_start, take.range_end) {
    (Some(start_expr), None) => eval_const_int64(start_expr) == Some(1L)
    _ => false
  }
}

///|
fn decl_has_wildcard_and_singles_rq(decl : TableDecl) -> Bool {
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
fn decl_has_window_inner_rq(
  query : Query,
  decl : TableDecl,
  visited : Array[Int32],
) -> Bool {
  if visited.contains(decl.id) {
    return false
  }
  match decl.relation.kind {
    Pipeline(trs) => {
      let next_visited = visited.copy()
      next_visited.push(decl.id)
      for tr in trs {
        match tr {
          From(tref) | Join(_, tref, _, _) | SetOp(_, tref, _, _) =>
            if query.table_decl(tref.source) is Some(up) &&
              decl_has_window_inner_rq(query, up, next_visited) {
              return true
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
fn decl_has_trailing_untaken_sort_inner_rq(
  query : Query,
  decl : TableDecl,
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
              stage_has_take = false
            } else {
              if !take.sort.is_empty() {
                has_active_sort = true
              }
              if !take_is_noop_rq(take) {
                stage_has_take = true
              }
            }
          Aggregate(_, _) | SetOp(_, _, _, _) => {
            has_active_sort = false
            stage_has_take = false
            saw_aggregate = true
          }
          Join(_, _, _, _) | Filter(_) | Compute(_) | Select(_) =>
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
        if trs[0] is From(inner_tref) &&
          query.table_decl(inner_tref.source) is Some(upstream) {
          let next_visited = visited.copy()
          next_visited.push(decl.id)
          return decl_has_trailing_untaken_sort_inner_rq(
            query, upstream, next_visited,
          )
        }
      }
      false
    }
    _ => false
  }
}

///|
fn downstream_selects_tref_wildcard_rq(
  query : Query,
  transforms : Array[Transform],
  from_idx : Int32,
  tref : TableRef,
) -> Bool {
  let wc_cids : Map[Int32, Bool] = Map([])
  for pair in tref.columns {
    if pair.0 == Wildcard {
      wc_cids.set(pair.1, true)
    }
  }
  for i in from_idx..<transforms.length() {
    match transforms[i] {
      Select(cids) => {
        for cid in cids {
          if wc_cids.contains(cid) {
            return true
          }
          if query.column_meta(cid) is Some(meta) &&
            meta.origin is TableWildcard(_, tid) &&
            tid == tref.id {
            return true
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
          if query.column_meta(l_cid) is Some(meta) &&
            meta.origin is TableWildcard(_, tid) &&
            tid == tref.id {
            return true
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
fn open_consumer_must_inline_decl_rq(
  query : Query,
  decl : TableDecl,
  tref : TableRef,
  transforms : Array[Transform],
) -> Bool {
  if !decl_has_wildcard_and_singles_rq(decl) {
    return false
  }
  let extra_single_cids : Map[Int32, Bool] = Map([])
  let extra_single_names : Map[String, Bool] = Map([])
  let decl_col_count = decl.relation.columns.length()
  for i in 0..<decl_col_count {
    match decl.relation.columns[i] {
      Single(None) => return true
      Single(Some(name)) => {
        extra_single_names.set(to_ascii_lower(name), true)
        if i < tref.columns.length() {
          extra_single_cids.set(tref.columns[i].1, true)
        }
      }
      Wildcard => ()
    }
  }
  if decl_has_window_inner_rq(query, decl, []) {
    return true
  }
  let mut wc_offset : Int32 = -1
  let mut wc_count : Int32 = 0
  let decl_cids : Array[Int32] = []
  if tref.columns.length() < decl_col_count {
    return true
  }
  for j in 0..<decl_col_count {
    let (rel_col, cid) = tref.columns[j]
    decl_cids.push(cid)
    if rel_col == Wildcard {
      wc_offset = j
      wc_count += 1
    }
  }
  if wc_count != 1 || wc_offset < 0 {
    return true
  }
  let tref_wc_cid = decl_cids[wc_offset]
  let last_tr_idx = transforms.length() - 1
  for ti in 1..<transforms.length() {
    if transforms[ti] is Select(scids) {
      let scid_pos : Map[Int32, Int32] = Map([])
      let scid_count : Map[Int32, Int32] = Map([])
      for idx in 0..<scids.length() {
        let scid = scids[idx]
        if !scid_pos.contains(scid) {
          scid_pos.set(scid, idx)
        }
        scid_count.set(scid, scid_count.get(scid).unwrap_or(0) + 1)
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
  }
  let cid_shadows_extra = fn(rcid : Int32) -> Bool {
    match query.column_meta(rcid) {
      Some(meta) =>
        match meta.origin {
          TableColumn(_, _, cname) =>
            extra_single_names.contains(to_ascii_lower(cname))
          LoopCol(_, _) | SetOp(_, _, _) =>
            match meta.name {
              Some(cname) if !cname.is_empty() =>
                extra_single_names.contains(to_ascii_lower(cname))
              _ => false
            }
          _ => false
        }
      None => false
    }
  }
  if decl.relation.kind is Pipeline(inner_trs) {
    for tr in inner_trs {
      let refs : Array[Int32] = []
      let seen : Map[Int32, Bool] = Map([])
      match tr {
        Compute(comp) => collect_compute_cids_rq(comp, refs, seen)
        Filter(pred) | Join(_, _, pred, _) =>
          collect_expr_cids_iter(pred, refs, seen)
        Sort(sorts) =>
          for cs in sorts {
            refs.push(cs.column)
          }
        Take(take) => {
          for pcid in take.partition {
            refs.push(pcid)
          }
          for cs in take.sort {
            refs.push(cs.column)
          }
        }
        Aggregate(part_cids, agg_cids) => {
          for rcid in part_cids {
            refs.push(rcid)
          }
          for rcid in agg_cids {
            refs.push(rcid)
          }
        }
        _ => ()
      }
      for rcid in refs {
        if cid_shadows_extra(rcid) {
          return true
        }
      }
    }
  }
  for i in 1..<transforms.length() {
    let refs : Array[Int32] = []
    let seen : Map[Int32, Bool] = Map([])
    match transforms[i] {
      Filter(pred) | Join(_, _, pred, _) =>
        collect_expr_cids_iter(pred, refs, seen)
      Compute(comp) => collect_compute_cids_rq(comp, refs, seen)
      Sort(sorts) =>
        for cs in sorts {
          refs.push(cs.column)
        }
      Take(take) => {
        for pcid in take.partition {
          refs.push(pcid)
        }
        for cs in take.sort {
          refs.push(cs.column)
        }
      }
      Aggregate(part_cids, agg_cids) => {
        for cid in part_cids {
          refs.push(cid)
        }
        for cid in agg_cids {
          refs.push(cid)
        }
      }
      SetOp(_, _, mapping, _) =>
        for triple in mapping {
          refs.push(triple.1)
        }
      _ => ()
    }
    for cid in refs {
      if extra_single_cids.contains(cid) {
        return true
      }
    }
  }
  false
}

///|
/// Pure dialect-independent predicate shared between the SQL Anchor planner
/// and detailed lineage determining whether a leading `From(tref)` pointing to
/// `decl` is inlined into `transforms` rather than materialized as a standalone CTE.
pub fn should_inline_from_table_decl(
  query : Query,
  decl : TableDecl,
  tref : TableRef,
  transforms : Array[Transform],
) -> Bool {
  let consumer_is_open = downstream_selects_tref_wildcard_rq(
    query, transforms, 1, tref,
  )
  let must_inline_for_sort = decl_has_trailing_untaken_sort_inner_rq(
    query,
    decl,
    [],
  )
  let must_inline_for_open = consumer_is_open &&
    open_consumer_must_inline_decl_rq(query, decl, tref, transforms)
  let must_inline_for_closed_wc = !consumer_is_open &&
    decl_has_wildcard_and_singles_rq(decl)
  let must_inline_for_window = decl_has_wildcard_and_singles_rq(decl) &&
    decl_has_window_inner_rq(query, decl, [])
  must_inline_for_sort ||
  must_inline_for_open ||
  must_inline_for_closed_wc ||
  must_inline_for_window
}

///|
fn remap_cid_rq(cid : Int32, remap : Map[Int32, Int32]) -> Int32 {
  match remap.get(cid) {
    Some(m) => m
    None => cid
  }
}

///|
fn remap_expr_rq(expr : Expr, remap : Map[Int32, Int32]) -> Expr {
  let kind : ExprKind = match expr.kind {
    ColumnRef(cid) => ColumnRef(remap_cid_rq(cid, remap))
    Literal(_) | Param(_) => expr.kind
    Unary(op, inner) => Unary(op, remap_expr_rq(inner, remap))
    Binary(op, lhs, rhs) =>
      Binary(op, remap_expr_rq(lhs, remap), remap_expr_rq(rhs, remap))
    BuiltinCall(name, args) =>
      BuiltinCall(name, [ for a in args => remap_expr_rq(a, remap) ])
    Cast(inner, ty) => Cast(remap_expr_rq(inner, remap), ty)
    Case(branches, otherwise) =>
      Case(
        [
          for pair in branches => {
            (remap_expr_rq(pair.0, remap), remap_expr_rq(pair.1, remap))
          }
        ],
        match otherwise {
          Some(o) => Some(remap_expr_rq(o, remap))
          None => None
        },
      )
    SString(parts) =>
      SString(
        [
          for part in parts => {
            match part {
              Literal(s) => Literal(s)
              Expr(e, fmt) => Expr(remap_expr_rq(e, remap), fmt)
            }
          }
        ],
      )
    FString(parts) =>
      FString(
        [
          for part in parts => {
            match part {
              Literal(s) => Literal(s)
              Expr(e, fmt) => Expr(remap_expr_rq(e, remap), fmt)
            }
          }
        ],
      )
    Array(items) => Array([ for it in items => remap_expr_rq(it, remap) ])
    Range(s_opt, e_opt) =>
      Range(
        match s_opt {
          Some(s) => Some(remap_expr_rq(s, remap))
          None => None
        },
        match e_opt {
          Some(e) => Some(remap_expr_rq(e, remap))
          None => None
        },
      )
  }
  { kind, span: expr.span, }
}

///|
fn remap_sorts_rq(
  sorts : Array[ColumnSort],
  remap : Map[Int32, Int32],
) -> Array[ColumnSort] {
  [
    for s in sorts => {
      { direction: s.direction, column: remap_cid_rq(s.column, remap), }
    }
  ]
}

///|
fn remap_window_rq(win : Window, remap : Map[Int32, Int32]) -> Window {
  {
    frame: match win.frame {
      Some(fr) =>
        Some({
          kind: fr.kind,
          start: match fr.start {
            Some(s) => Some(remap_expr_rq(s, remap))
            None => None
          },
          end: match fr.end {
            Some(e) => Some(remap_expr_rq(e, remap))
            None => None
          },
        })
      None => None
    },
    partition: [
      for p in win.partition => remap_cid_rq(p, remap)
    ],
    sort: remap_sorts_rq(win.sort, remap),
  }
}

///|
fn remap_transform_rq(tr : Transform, remap : Map[Int32, Int32]) -> Transform {
  match tr {
    Compute(comp) =>
      Compute({
        id: comp.id,
        expr: remap_expr_rq(comp.expr, remap),
        window: match comp.window {
          Some(w) => Some(remap_window_rq(w, remap))
          None => None
        },
        is_aggregation: comp.is_aggregation,
        name: comp.name,
        span: comp.span,
      })
    Filter(pred) => Filter(remap_expr_rq(pred, remap))
    Sort(sorts) => Sort(remap_sorts_rq(sorts, remap))
    Take(take) =>
      Take({
        range_start: match take.range_start {
          Some(e) => Some(remap_expr_rq(e, remap))
          None => None
        },
        range_end: match take.range_end {
          Some(e) => Some(remap_expr_rq(e, remap))
          None => None
        },
        partition: [
          for p in take.partition => remap_cid_rq(p, remap)
        ],
        sort: remap_sorts_rq(take.sort, remap),
      })
    Select(cids) => Select([ for cid in cids => remap_cid_rq(cid, remap) ])
    Join(side, right_tref, cond, jspan) =>
      Join(side, right_tref, remap_expr_rq(cond, remap), jspan)
    Aggregate(part_cids, agg_cids) =>
      Aggregate(
        [
          for cid in part_cids => remap_cid_rq(cid, remap)
        ],
        [
          for cid in agg_cids => remap_cid_rq(cid, remap)
        ],
      )
    SetOp(kind, bottom_tref, mapping, sspan) =>
      SetOp(
        kind,
        bottom_tref,
        [
          for t in mapping => (t.0, remap_cid_rq(t.1, remap), t.2)
        ],
        sspan,
      )
    other => other
  }
}

///|
fn inline_pipeline_from_decls_rq(
  query : Query,
  raw_transforms : Array[Transform],
  owner_tid : Int32?,
) -> Array[Transform] {
  let mut transforms = raw_transforms
  let inlined_decls : Array[Int32] = []
  if owner_tid is Some(tid) {
    inlined_decls.push(tid)
  }
  let mut steps : Int32 = 0
  while steps < 256 && !transforms.is_empty() {
    guard transforms[0] is From(tref) else { break }
    let decl = match query.table_decl(tref.source) {
      Some(d) => d
      None => break
    }
    if inlined_decls.contains(decl.id) {
      break
    }
    if !should_inline_from_table_decl(query, decl, tref, transforms) {
      break
    }
    guard decl.relation.kind is Pipeline(inner_trs) else { break }
    if inner_trs.length() < 2 {
      break
    }
    guard inner_trs[inner_trs.length() - 1] is Select(inner_sel_cids) else {
      break
    }
    if inner_sel_cids.length() != decl.relation.columns.length() ||
      tref.columns.length() < decl.relation.columns.length() {
      break
    }
    inlined_decls.push(decl.id)
    steps += 1
    let remap : Map[Int32, Int32] = Map([])
    for i in 0..<inner_sel_cids.length() {
      let (_, outer_cid) = tref.columns[i]
      remap.set(outer_cid, inner_sel_cids[i])
    }
    let merged : Array[Transform] = [inner_trs[0]]
    for i in 1..<(inner_trs.length() - 1) {
      merged.push(inner_trs[i])
    }
    for i in 1..<transforms.length() {
      merged.push(remap_transform_rq(transforms[i], remap))
    }
    transforms = merged
  }
  transforms
}

///|
/// Pure RQ analysis shared between the SQL Anchor planner and detailed lineage:
/// returns a map `rank_cid -> nested_window_cids` ONLY for live `std.rank` and
/// `std.rank_dense` computes in `transforms` whose operand reaches >= 1 nested
/// window `Compute`. Dropped `rank`/`rank_dense` outputs and all `std.row_number`
/// computes are excluded.
pub fn compute_live_rank_window_deps(
  transforms : Array[Transform],
) -> Map[Int32, Array[Int32]] {
  let computes : Map[Int32, Compute] = Map([])
  let compute_order : Array[Int32] = []
  let mut has_rank = false
  for tr in transforms {
    if tr is Compute(comp) {
      computes.set(comp.id, comp)
      compute_order.push(comp.id)
      if rank_validation_arg_rq(comp) is Some((name, _)) &&
        (name == "std.rank" || name == "std.rank_dense") {
        has_rank = true
      }
    }
  }
  let out : Map[Int32, Array[Int32]] = Map([])
  if !has_rank {
    return out
  }

  let rank_win_deps_local : Map[Int32, Array[Int32]] = Map([])
  for tr in transforms {
    if tr is Compute(comp) &&
      rank_validation_arg_rq(comp) is Some((name, arg)) &&
      (name == "std.rank" || name == "std.rank_dense") {
      let arg_refs : Array[Int32] = []
      collect_expr_cids_iter(arg, arg_refs, Map([]))
      let arg_deps = collect_compute_closure_rq(arg_refs, computes)
      let win_deps : Array[Int32] = []
      for dep_cid in compute_order {
        if dep_cid != comp.id &&
          arg_deps.contains(dep_cid) &&
          computes.get(dep_cid) is Some(dep_comp) &&
          dep_comp.window is Some(_) {
          win_deps.push(dep_cid)
        }
      }
      if !win_deps.is_empty() {
        rank_win_deps_local.set(comp.id, win_deps)
      }
    }
  }
  if rank_win_deps_local.is_empty() {
    return out
  }

  let live_all = compute_live_cids_in_transforms(
    transforms, computes, rank_win_deps_local,
  )
  for rank_cid in compute_order {
    if live_all.contains(rank_cid) {
      match rank_win_deps_local.get(rank_cid) {
        Some(win_deps) => out.set(rank_cid, win_deps)
        None => ()
      }
    }
  }
  out
}

///|
fn compute_live_cids_in_transforms(
  transforms : Array[Transform],
  computes : Map[Int32, Compute],
  rank_win_deps_local : Map[Int32, Array[Int32]],
) -> Map[Int32, Bool] {
  let root_refs : Array[Int32] = []
  let root_seen : Map[Int32, Bool] = Map([])
  let add_root = fn(cid : Int32) -> Unit {
    if !root_seen.contains(cid) {
      root_seen.set(cid, true)
      root_refs.push(cid)
    }
  }
  for tr in transforms {
    match tr {
      Filter(expr) | Join(_, _, expr, _) =>
        collect_expr_cids_iter(expr, root_refs, root_seen)
      Aggregate(part_cids, agg_cids) => {
        for cid in part_cids {
          add_root(cid)
        }
        for cid in agg_cids {
          add_root(cid)
        }
      }
      Sort(sorts) =>
        for cs in sorts {
          add_root(cs.column)
        }
      Take(take) => {
        for pcid in take.partition {
          add_root(pcid)
        }
        for cs in take.sort {
          add_root(cs.column)
        }
        if take.range_start is Some(e) {
          collect_expr_cids_iter(e, root_refs, root_seen)
        }
        if take.range_end is Some(e) {
          collect_expr_cids_iter(e, root_refs, root_seen)
        }
      }
      Select(cids) =>
        for cid in cids {
          add_root(cid)
        }
      SetOp(_, _, mapping, _) =>
        for triple in mapping {
          let (_, l_cid, _) = triple
          add_root(l_cid)
        }
      _ => ()
    }
  }

  let live_all : Map[Int32, Bool] = Map([])
  let queue : Array[Int32] = root_refs.copy()
  let mut qi = 0
  while qi < queue.length() {
    let cid = queue[qi]
    qi += 1
    if !live_all.contains(cid) && computes.get(cid) is Some(comp) {
      live_all.set(cid, true)
      collect_compute_cids_rq(comp, queue, Map([]))
      match rank_win_deps_local.get(cid) {
        Some(win_deps) =>
          for wcid in win_deps {
            queue.push(wcid)
          }
        None => ()
      }
    }
  }
  live_all
}

///|
fn collect_reachable_relations(
  query : Query,
) -> Array[(Int32?, String?, Relation)] {
  let out : Array[(Int32?, String?, Relation)] = []
  let visited_tids : Map[Int32, Bool] = Map([])
  let pending_tids : Array[Int32] = []

  let enqueue_tref = fn(tref : TableRef) -> Unit {
    if !visited_tids.contains(tref.source) {
      visited_tids.set(tref.source, true)
      pending_tids.push(tref.source)
    }
  }
  let scan_rel = fn(rel : Relation) -> Unit {
    match rel.kind {
      Pipeline(transforms) =>
        for tr in transforms {
          match tr {
            From(tref) | Join(_, tref, _, _) | SetOp(_, tref, _, _) =>
              enqueue_tref(tref)
            _ => ()
          }
        }
      Loop(init_ref, self_ref, step) => {
        enqueue_tref(init_ref)
        enqueue_tref(self_ref)
        for tr in step {
          match tr {
            From(tref) | Join(_, tref, _, _) | SetOp(_, tref, _, _) =>
              enqueue_tref(tref)
            _ => ()
          }
        }
      }
      _ => ()
    }
  }

  out.push((None, None, query.relation))
  scan_rel(query.relation)
  let mut idx = 0
  while idx < pending_tids.length() {
    let tid = pending_tids[idx]
    idx += 1
    match query.table_decl(tid) {
      Some(tbl) => {
        out.push((Some(tbl.id), tbl.name, tbl.relation))
        scan_rel(tbl.relation)
      }
      None => ()
    }
  }
  out
}

///|
/// Inspect all reachable structured file sources (`std.read_csv`, `std.read_parquet`,
/// `std.read_json`) in `query`. Unreachable dead `TableDecl`s and arbitrary raw
/// `s"..."` relations are excluded.
pub fn inspect_file_sources(
  query : Query,
) -> Array[(Int32?, String?, ReadFileSpec)] {
  let out : Array[(Int32?, String?, ReadFileSpec)] = []
  for item in collect_reachable_relations(query) {
    let (tid_opt, name_opt, rel) = item
    if rel.kind is SString(parts) {
      if parse_read_file_sstring(parts) is Some(spec) {
        out.push((tid_opt, name_opt, spec))
      }
    }
  }
  out
}

///|
/// Inspect all live `std.rank` / `std.rank_dense` nested-window execution dependencies
/// across materialized relations in `query`, applying the exact same dialect-independent
/// `From(TableDecl)` inlining + remapping as the SQL Anchor planner and also tracing
/// live `rank` operands across materialized CTE column boundaries.
pub fn inspect_rank_execution_deps(query : Query) -> Array[RankExecutionDep] {
  // 1. Collect materialized pipelines (after SQL-consistent `From(TableDecl)` inlining)
  //    so inlined `let` declarations are NOT analyzed as standalone dead CTEs.
  let mat_pipelines : Array[(Int32?, Array[Transform])] = []
  let visited_tids : Map[Int32, Bool] = Map([])
  let pending_tids : Array[Int32] = []
  let tref_by_id : Map[Int32, TableRef] = Map([])
  let cid_tref_slot : Map[Int32, (Int32, Int32)] = Map([])
  let loop_init_by_tid : Map[Int32, Array[Int32]] = Map([])

  let register_tref = fn(tref : TableRef) -> Unit {
    tref_by_id.set(tref.id, tref)
    for slot in 0..<tref.columns.length() {
      let (_, cid) = tref.columns[slot]
      if !cid_tref_slot.contains(cid) {
        cid_tref_slot.set(cid, (tref.id, slot))
      }
    }
    if !visited_tids.contains(tref.source) {
      visited_tids.set(tref.source, true)
      pending_tids.push(tref.source)
    }
  }
  let record_relation = fn(tid_opt : Int32?, rel : Relation) -> Unit {
    match rel.kind {
      Pipeline(raw_trs) => {
        let inlined = inline_pipeline_from_decls_rq(query, raw_trs, tid_opt)
        mat_pipelines.push((tid_opt, inlined))
        for tr in inlined {
          match tr {
            From(tref) | Join(_, tref, _, _) | SetOp(_, tref, _, _) =>
              register_tref(tref)
            _ => ()
          }
        }
      }
      Loop(init_ref, self_ref, raw_step) => {
        register_tref(init_ref)
        if tid_opt is Some(loop_tid) {
          loop_init_by_tid.set(
            loop_tid,
            [
              for pair in init_ref.columns => pair.1
            ],
          )
        }
        tref_by_id.set(self_ref.id, self_ref)
        for slot in 0..<self_ref.columns.length() {
          let (_, cid) = self_ref.columns[slot]
          if !cid_tref_slot.contains(cid) {
            cid_tref_slot.set(cid, (self_ref.id, slot))
          }
        }
        let inlined_step = inline_pipeline_from_decls_rq(
          query, raw_step, tid_opt,
        )
        mat_pipelines.push((tid_opt, inlined_step))
        for tr in inlined_step {
          match tr {
            From(tref) | Join(_, tref, _, _) | SetOp(_, tref, _, _) =>
              register_tref(tref)
            _ => ()
          }
        }
      }
      _ => ()
    }
  }

  record_relation(None, query.relation)
  let mut p_idx = 0
  while p_idx < pending_tids.length() {
    let tid = pending_tids[p_idx]
    p_idx += 1
    if query.table_decl(tid) is Some(tbl) {
      record_relation(Some(tbl.id), tbl.relation)
    }
  }

  // 2. Index all materialized computes, `SetOp` column mappings, and each materialized
  //    TableDecl's final Select cids so live `rank` operands resolve across CTEs,
  //    `append`/`remove`/`intersect` arms, and `loop` initial relations.
  let all_computes : Map[Int32, Compute] = Map([])
  let all_compute_order : Array[Int32] = []
  let seen_order : Map[Int32, Bool] = Map([])
  let mat_select_by_tid : Map[Int32, Array[Int32]] = Map([])
  let setop_inputs : Map[Int32, (Int32, Int32)] = Map([])
  for pair in mat_pipelines {
    let (tid_opt, trs) = pair
    let mut last_sel : Array[Int32]? = None
    for tr in trs {
      match tr {
        Compute(comp) => {
          all_computes.set(comp.id, comp)
          if !seen_order.contains(comp.id) {
            seen_order.set(comp.id, true)
            all_compute_order.push(comp.id)
          }
        }
        SetOp(_, _, mapping, _) =>
          for triple in mapping {
            let (out_cid, left_cid, right_cid) = triple
            setop_inputs.set(out_cid, (left_cid, right_cid))
          }
        Select(cids) => last_sel = Some(cids)
        _ => ()
      }
    }
    if (tid_opt, last_sel) is (Some(tid), Some(sel_cids)) {
      mat_select_by_tid.set(tid, sel_cids)
    }
  }

  // Helper: iteratively collect all Computes reachable from `initial_refs`, traversing
  // intra-pipeline Computes, `SetOp` branch mappings, materialized CTE TableRef slots,
  // and `Loop` initial relation slots.
  let collect_cross_cte_closure = fn(
    initial_refs : Array[Int32],
  ) -> Map[Int32, Bool] {
    let visited_cids : Map[Int32, Bool] = Map([])
    let found_computes : Map[Int32, Bool] = Map([])
    let queue : Array[Int32] = initial_refs.copy()
    let mut qi = 0
    while qi < queue.length() {
      let cid = queue[qi]
      qi += 1
      if visited_cids.contains(cid) {
        continue
      }
      visited_cids.set(cid, true)
      match all_computes.get(cid) {
        Some(comp) => {
          found_computes.set(cid, true)
          collect_compute_cids_rq(comp, queue, Map([]))
        }
        None => {
          if setop_inputs.get(cid) is Some((left_cid, right_cid)) {
            queue.push(left_cid)
            queue.push(right_cid)
          }
          // Follow materialized CTE TableRef slot -> target TableDecl's final Select / Loop init cids
          if cid_tref_slot.get(cid) is Some((tref_id, slot)) &&
            tref_by_id.get(tref_id) is Some(tref) {
            if mat_select_by_tid.get(tref.source) is Some(sel_cids) &&
              slot >= 0 &&
              slot < sel_cids.length() {
              queue.push(sel_cids[slot])
            }
            if loop_init_by_tid.get(tref.source) is Some(init_cids) &&
              slot >= 0 &&
              slot < init_cids.length() {
              queue.push(init_cids[slot])
            }
          }
        }
      }
    }
    found_computes
  }

  let out : Array[RankExecutionDep] = []
  for pair in mat_pipelines {
    let (tid_opt, trs) = pair
    let local_computes : Map[Int32, Compute] = Map([])
    let mut has_rank = false
    for tr in trs {
      if tr is Compute(comp) {
        local_computes.set(comp.id, comp)
        if rank_validation_arg_rq(comp) is Some((name, _)) &&
          (name == "std.rank" || name == "std.rank_dense") {
          has_rank = true
        }
      }
    }
    if !has_rank {
      continue
    }

    // Intra-pipeline deps (matches SQL `compute_live_rank_window_deps`) + cross-CTE window deps.
    let intra_live = compute_live_rank_window_deps(trs)
    let live_cids = compute_live_cids_in_transforms(
      trs, local_computes, intra_live,
    )

    for tr in trs {
      if tr is Compute(comp) &&
        live_cids.contains(comp.id) &&
        rank_validation_arg_rq(comp) is Some((rank_fn, arg)) &&
        (rank_fn == "std.rank" || rank_fn == "std.rank_dense") {
        let win_deps : Array[Int32] = match intra_live.get(comp.id) {
          Some(existing) => existing.copy()
          None => []
        }
        let seen_win : Map[Int32, Bool] = Map([])
        for w in win_deps {
          seen_win.set(w, true)
        }
        // Also trace cross-CTE references inside `arg` to materialized CTE window computes.
        let arg_refs : Array[Int32] = []
        collect_expr_cids_iter(arg, arg_refs, Map([]))
        let cross_closure = collect_cross_cte_closure(arg_refs)
        for dep_cid in all_compute_order {
          if dep_cid != comp.id &&
            !seen_win.contains(dep_cid) &&
            cross_closure.contains(dep_cid) &&
            all_computes.get(dep_cid) is Some(dep_comp) &&
            dep_comp.window is Some(_) {
            seen_win.set(dep_cid, true)
            win_deps.push(dep_cid)
          }
        }
        if win_deps.is_empty() {
          continue
        }

        let closure = collect_cross_cte_closure(win_deps)
        let params : Array[String] = []
        let seen_params : Map[String, Bool] = Map([])
        let mut has_opaque_sstring = false
        for cid in all_compute_order {
          if closure.contains(cid) && all_computes.get(cid) is Some(dep_comp) {
            // Skip validation-only `rank`/`rank_dense`/`row_number` operands, matching
            // SQL runtime execution and `collect_compute_cids_rq`.
            if rank_validation_arg_rq(dep_comp) is None &&
              collect_expr_sstring_and_params(
                dep_comp.expr,
                params,
                seen_params,
              ) {
              has_opaque_sstring = true
            }
            if dep_comp.window is Some(w) && w.frame is Some(fr) {
              if fr.start is Some(se) &&
                collect_expr_sstring_and_params(se, params, seen_params) {
                has_opaque_sstring = true
              }
              if fr.end is Some(ee) &&
                collect_expr_sstring_and_params(ee, params, seen_params) {
                has_opaque_sstring = true
              }
            }
          }
        }
        params.sort()
        out.push({
          table_id: tid_opt,
          rank_cid: comp.id,
          rank_name: comp.name,
          rank_fn,
          dependency_cids: win_deps,
          has_opaque_sstring,
          params,
          span: comp.span,
        })
      }
    }
  }
  out
}
