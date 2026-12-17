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
/// Perform one case-preserving ASCII `%XX` percent-decoding pass (0x20..0x7E only).
/// Returns `(decoded, changed)`.
fn percent_decode_ascii_once(raw : String) -> (String, Bool) {
  let chars : Array[Char] = []
  for ch in raw {
    chars.push(ch)
  }
  let n = chars.length()
  let sb = StringBuilder()
  let mut changed = false
  let mut i = 0
  while i < n {
    if chars[i] == '%' && i + 2 < n {
      match (hex_nibble(chars[i + 1]), hex_nibble(chars[i + 2])) {
        (Some(hi), Some(lo)) => {
          let byte = (hi << 4) | lo
          if byte == 0x09 ||
            byte == 0x0A ||
            byte == 0x0D ||
            (byte >= 0x20 && byte <= 0x7E) {
            sb.write_char(byte.unsafe_to_char())
            changed = true
            i += 3
            continue
          }
        }
        _ => ()
      }
    }
    sb.write_char(chars[i])
    i += 1
  }
  (sb.to_string(), changed)
}

///|
const URI_REDACT_MAX_DEPTH : Int32 = 2

///|
const URI_REDACT_MAX_OPS : Int32 = 20_000

///|
fn uri_charge_ops(ops_budget : Array[Int32], cost : Int32) -> Bool {
  if cost <= 0 {
    return true
  }
  if cost > URI_REDACT_MAX_OPS - ops_budget[0] {
    ops_budget[0] = URI_REDACT_MAX_OPS + 1
    return false
  }
  ops_budget[0] += cost
  true
}

///|
fn uri_budget_exhausted(ops_budget : Array[Int32]) -> Bool {
  ops_budget[0] > URI_REDACT_MAX_OPS
}

///|
fn chars_slice_to_string(
  chars : Array[Char],
  start : Int32,
  end : Int32,
) -> String {
  let sb = StringBuilder()
  for i in start..<end {
    sb.write_char(chars[i])
  }
  sb.to_string()
}

///|
fn string_has_percent(s : String) -> Bool {
  for ch in s {
    if ch == '%' {
      return true
    }
  }
  false
}

///|
/// Normalize a URI query/fragment parameter key: up to 4 rounds of ASCII `%XX`
/// percent-decoding, ASCII whitespace trim, lowercase folding, and `-` -> `_` mapping.
/// Returns `(normalized_key, exceeded_limit)` where `exceeded_limit` is `true` when
/// the key still mutates on a 5th decode pass (5x+ nested encoding) or `ops_budget`
/// is exhausted, signalling callers to fail closed.
fn normalize_uri_param_key_checked(
  raw_key : String,
  ops_budget : Array[Int32],
) -> (String, Bool) {
  let mut cur = raw_key
  let mut changed_last = false
  for _ in 0..<4 {
    if !uri_charge_ops(ops_budget, 1 + cur.length() / 32) {
      return ("", true)
    }
    let (next, changed) = percent_decode_ascii_once(cur)
    cur = next
    changed_last = changed
    if !changed {
      break
    }
  }
  if changed_last {
    if !uri_charge_ops(ops_budget, 1 + cur.length() / 32) {
      return ("", true)
    }
    let (_, still_changing) = percent_decode_ascii_once(cur)
    if still_changing {
      return ("", true)
    }
  }
  let chars : Array[Char] = []
  for ch in cur {
    chars.push(ch)
  }
  let mut start = 0
  let mut end = chars.length()
  while start < end &&
        (
          chars[start] == ' ' ||
          chars[start] == '\t' ||
          chars[start] == '\r' ||
          chars[start] == '\n'
        ) {
    start += 1
  }
  while end > start &&
        (
          chars[end - 1] == ' ' ||
          chars[end - 1] == '\t' ||
          chars[end - 1] == '\r' ||
          chars[end - 1] == '\n'
        ) {
    end -= 1
  }
  let sb = StringBuilder()
  for i in start..<end {
    let ch = chars[i]
    let c = ch.to_int()
    if ch == '-' {
      sb.write_char('_')
    } else if c >= 65 && c <= 90 {
      sb.write_char((c + 32).unsafe_to_char())
    } else {
      sb.write_char(ch)
    }
  }
  (sb.to_string(), false)
}

///|
fn is_sensitive_query_param(name : String, ops_budget : Array[Int32]) -> Bool {
  let (norm, exceeded) = normalize_uri_param_key_checked(name, ops_budget)
  if exceeded {
    return true
  }
  match norm {
    "token"
    | "access_token"
    | "id_token"
    | "refresh_token"
    | "session_token"
    | "auth_token"
    | "oauth_token"
    | "x_auth_token"
    | "auth"
    | "authorization"
    | "bearer"
    | "jwt"
    | "sig"
    | "signature"
    | "secret"
    | "secret_key"
    | "secret_access_key"
    | "client_secret"
    | "api_secret"
    | "token_secret"
    | "password"
    | "passwd"
    | "pwd"
    | "pass"
    | "pw"
    | "key"
    | "apikey"
    | "api_key"
    | "x_api_key"
    | "access_key"
    | "client_key"
    | "signing_key"
    | "session_key"
    | "private_key"
    | "privatekey"
    | "credential"
    | "credentials"
    | "sas"
    | "sastoken"
    | "sas_token"
    | "sharedaccesssignature"
    | "aws_access_key_id"
    | "aws_secret_access_key"
    | "aws_session_token"
    | "x_amz_signature"
    | "x_amz_credential"
    | "x_amz_security_token"
    | "awsaccesskeyid"
    | "x_goog_signature"
    | "x_goog_credential"
    | "x_goog_security_token"
    | "googleaccessid"
    | "security_token"
    | "x_oss_signature"
    | "x_oss_credential"
    | "x_oss_security_token"
    | "ossaccesskeyid"
    | "x_cos_signature"
    | "x_cos_credential"
    | "x_cos_security_token"
    | "q_ak"
    | "q_signature"
    | "q_sign_algorithm"
    | "q_key_time" => true
    _ => false
  }
}

///|
/// Detect URI authority start index: RFC 3986 `scheme://` (`ALPHA *( ALPHA / DIGIT / "+" / "-" / "." )`,
/// returns index after `://`) or scheme-relative `//host/...` (returns `2`).
/// Rejects parameter syntax (`=`, `&`, `;`, `?`, `#`, `%`, etc.) before `://` so encoded
/// key=value segments like `token=https://...` are never misclassified as URI schemes.
fn find_uri_authority_start(chars : Array[Char]) -> Int32 {
  let n = chars.length()
  if n >= 2 && chars[0] == '/' && chars[1] == '/' {
    return 2
  }
  if n < 4 {
    return -1
  }
  let c0 = chars[0]
  let c0_alpha = (c0 >= 'a' && c0 <= 'z') || (c0 >= 'A' && c0 <= 'Z')
  if !c0_alpha {
    return -1
  }
  let mut i = 1
  while i + 2 < n {
    let ch = chars[i]
    if ch == ':' && chars[i + 1] == '/' && chars[i + 2] == '/' {
      return i + 3
    }
    let valid_scheme_char = (ch >= 'a' && ch <= 'z') ||
      (ch >= 'A' && ch <= 'Z') ||
      (ch >= '0' && ch <= '9') ||
      ch == '+' ||
      ch == '-' ||
      ch == '.'
    if !valid_scheme_char {
      return -1
    }
    i += 1
  }
  -1
}

///|
/// Return `true` when `s` looks like a URI with `scheme://` or scheme-relative `//`.
fn looks_like_uri(s : String) -> Bool {
  let chars : Array[Char] = []
  for ch in s {
    chars.push(ch)
  }
  find_uri_authority_start(chars) >= 0
}

///|
fn is_benign_hostname_slice(
  chars : Array[Char],
  start : Int32,
  end : Int32,
  require_dot : Bool,
) -> Bool {
  if start >= end {
    return false
  }
  if !require_dot &&
    chars[start] == '[' &&
    chars[end - 1] == ']' &&
    end - start >= 4 {
    return true
  }
  let mut has_dot = false
  for k in start..<end {
    let c = chars[k]
    if c == '.' {
      has_dot = true
    } else if !((c >= 'a' && c <= 'z') ||
      (c >= 'A' && c <= 'Z') ||
      (c >= '0' && c <= '9') ||
      c == '-') {
      return false
    }
  }
  if has_dot {
    return chars[start] != '.' && chars[end - 1] != '.'
  }
  if require_dot {
    return false
  }
  if end - start == 9 {
    return to_ascii_lower(chars_slice_to_string(chars, start, end)) ==
      "localhost"
  }
  false
}

///|
/// Return `true` when `auth_prefix` (the slice after `scheme://` or `//` before any
/// `/`, `?`, `#`, `&`, `;`) is strictly a benign hostname or `hostname:port` (1..65535),
/// never an ambiguous bare `u:123` username:password.
fn looks_like_benign_host_or_hostport(auth_prefix : String) -> Bool {
  let chars : Array[Char] = []
  for ch in auth_prefix {
    chars.push(ch)
  }
  let n = chars.length()
  if n == 0 {
    return false
  }
  let mut colon : Int32 = -1
  let mut in_bracket = false
  for i in 0..<n {
    let c = chars[i]
    if c == '[' {
      in_bracket = true
    } else if c == ']' {
      in_bracket = false
    } else if c == ':' && !in_bracket {
      if colon >= 0 {
        return false
      }
      colon = i
    }
  }
  if colon < 0 {
    return is_benign_hostname_slice(chars, 0, n, false)
  }
  if !is_benign_hostname_slice(chars, 0, colon, false) {
    return false
  }
  let port_len = n - (colon + 1)
  if port_len <= 0 || port_len > 5 {
    return false
  }
  let mut port_val : Int32 = 0
  for k in (colon + 1)..<n {
    let c = chars[k]
    if c < '0' || c > '9' {
      return false
    }
    port_val = port_val * 10 + (c.to_int() - '0'.to_int())
  }
  port_val >= 1 && port_val <= 65535
}

///|
/// Decode `raw` by at most `max_rounds` ASCII percent-decoding passes (each bounded
/// by `ops_budget`). Returns `(decoded, rounds_applied, fail_closed)`.
/// If `max_rounds >= 4` and a 5th pass still mutates the string (5x+ nested encoding),
/// or `ops_budget` is exhausted, sets `fail_closed = true`.
fn decode_up_to_rounds(
  raw : String,
  max_rounds : Int32,
  ops_budget : Array[Int32],
) -> (String, Int32, Bool) {
  if max_rounds <= 0 || !string_has_percent(raw) {
    return (raw, 0, false)
  }
  let mut cur = raw
  let mut applied : Int32 = 0
  let mut changed_last = false
  for _ in 0..<max_rounds {
    if !uri_charge_ops(ops_budget, 1 + cur.length() / 32) {
      return ("", applied, true)
    }
    let (next, chg) = percent_decode_ascii_once(cur)
    changed_last = chg
    if !chg {
      break
    }
    cur = next
    applied += 1
  }
  if max_rounds >= 4 && applied == 4 && changed_last {
    if !uri_charge_ops(ops_budget, 1 + cur.length() / 32) {
      return ("", 5, true)
    }
    let (_, still_changing) = percent_decode_ascii_once(cur)
    if still_changing {
      return ("", 5, true)
    }
  }
  (cur, applied, false)
}

///|
/// Return `(is_uri, fail_closed)` checking whether `s` begins with a URI authority
/// (`scheme://` or `//`) either raw or after up to 4 rounds of percent-decoding.
fn starts_with_uri_authority_bounded(
  s : String,
  ops_budget : Array[Int32],
) -> (Bool, Bool) {
  if looks_like_uri(s) {
    return (true, false)
  }
  if !string_has_percent(s) {
    return (false, false)
  }
  let mut cur = s
  let mut changed_last = false
  for _ in 0..<4 {
    if !uri_charge_ops(ops_budget, 1 + cur.length() / 32) {
      return (false, true)
    }
    let (next, chg) = percent_decode_ascii_once(cur)
    changed_last = chg
    if !chg {
      break
    }
    cur = next
    if looks_like_uri(cur) {
      return (true, false)
    }
  }
  if changed_last {
    if !uri_charge_ops(ops_budget, 1 + cur.length() / 32) {
      return (false, true)
    }
    let (_, still_changing) = percent_decode_ascii_once(cur)
    if still_changing {
      return (false, true)
    }
  }
  (false, false)
}

///|
/// Check whether `s` begins with an open URI authority (`scheme://` or `//` with no
/// `/`, `?`, or `#` after the authority start). Returns `(is_open, auth_prefix)`.
fn check_open_uri_authority_str(s : String) -> (Bool, String) {
  let cs : Array[Char] = []
  for ch in s {
    cs.push(ch)
  }
  let a = find_uri_authority_start(cs)
  if a < 0 {
    return (false, "")
  }
  for k in a..<cs.length() {
    let c = cs[k]
    if c == '/' || c == '?' || c == '#' {
      return (false, "")
    }
  }
  (true, chars_slice_to_string(cs, a, cs.length()))
}

///|
fn string_has_colon(s : String) -> Bool {
  for ch in s {
    if ch == ':' {
      return true
    }
  }
  false
}

///|
/// Return `true` when either the raw segment `raw_part` or its decoded form `pchars`
/// starts with a `key=...` parameter whose key is sensitive under `is_sensitive_query_param`.
fn segment_has_sensitive_key(
  raw_part : String,
  pchars : Array[Char],
  ops_budget : Array[Int32],
) -> Bool {
  let rchars : Array[Char] = []
  for ch in raw_part {
    rchars.push(ch)
  }
  let check_chars = fn(cs : Array[Char]) -> Bool {
    let mut eq_idx : Int32 = -1
    for i in 0..<cs.length() {
      let c = cs[i]
      if c == '/' || c == '?' || c == '#' || c == '@' {
        break
      }
      if c == '=' {
        eq_idx = i
        break
      }
    }
    if eq_idx > 0 {
      let key_str = chars_slice_to_string(cs, 0, eq_idx)
      return is_sensitive_query_param(key_str, ops_budget)
    }
    false
  }
  check_chars(rchars) || check_chars(pchars)
}

///|
/// Scan forward from `raw_sep` at a specific decode level `target_round` (`0..=4`) so
/// encoded structural characters (`%2F`, `%3F`, `%23`) decoded in a later round can never
/// mask a valid `@` discovered at an earlier round.
/// Returns `(bridged_sep, force_full_redact, saw_any_percent)`.
fn find_param_value_end_at_round(
  chars : Array[Char],
  val_start : Int32,
  raw_sep : Int32,
  end : Int32,
  target_round : Int32,
  ops_budget : Array[Int32],
) -> (Int32, Bool, Bool) {
  let seg_str = chars_slice_to_string(chars, val_start, raw_sep)
  let mut saw_pct = string_has_percent(seg_str)
  let (dec_prefix, prefix_rounds, prefix_fail) = decode_up_to_rounds(
    seg_str, target_round, ops_budget,
  )
  if prefix_fail {
    return (end, true, true)
  }
  let (is_open, auth_prefix) = check_open_uri_authority_str(dec_prefix)
  if !is_open {
    return (raw_sep, false, saw_pct)
  }
  let mut found_at = false
  let mut at_seg_end = raw_sep
  let mut at_all_amp = true
  let mut at_all_kv = true
  let mut at_any_sens = false
  let mut at_domain_benign = false
  let mut at_max_seg_rounds : Int32 = 0
  let mut running_all_amp = true
  let mut running_prev_kv = true
  let mut running_any_sens = false
  let mut cur_sep = raw_sep
  while cur_sep < end {
    let delim_ch = chars[cur_sep]
    let mut next_sep = cur_sep + 1
    while next_sep < end && chars[next_sep] != '&' && chars[next_sep] != ';' {
      next_sep += 1
    }
    if !uri_charge_ops(ops_budget, 1 + (next_sep - cur_sep) / 32) {
      return (end, true, saw_pct)
    }
    let part_str = chars_slice_to_string(chars, cur_sep + 1, next_sep)
    if string_has_percent(part_str) {
      saw_pct = true
    }
    let (dec_part, seg_rounds, seg_fail) = decode_up_to_rounds(
      part_str, target_round, ops_budget,
    )
    if seg_fail {
      return (end, true, true)
    }
    let pchars : Array[Char] = []
    for ch in dec_part {
      pchars.push(ch)
    }
    let seg_is_sens = segment_has_sensitive_key(part_str, pchars, ops_budget)
    if uri_budget_exhausted(ops_budget) {
      return (end, true, saw_pct)
    }
    let step_all_amp = running_all_amp && delim_ch == '&'
    let step_any_sens = running_any_sens || seg_is_sens
    let mut seg_last_at : Int32 = -1
    let mut seg_hit_boundary = false
    for k in 0..<pchars.length() {
      let c = pchars[k]
      if c == '/' || c == '?' || c == '#' {
        seg_hit_boundary = true
        break
      }
      if c == '@' {
        seg_last_at = k
      }
    }
    if seg_last_at >= 0 {
      found_at = true
      at_seg_end = next_sep
      at_all_amp = step_all_amp
      at_any_sens = step_any_sens
      let mut has_nonempty_eq = false
      for k in 0..<seg_last_at {
        if pchars[k] == '=' {
          if k > 0 {
            has_nonempty_eq = true
          }
          break
        }
      }
      at_all_kv = running_prev_kv && has_nonempty_eq
      at_domain_benign = !seg_hit_boundary &&
        is_benign_hostname_slice(pchars, seg_last_at + 1, pchars.length(), true)
      if seg_rounds > at_max_seg_rounds {
        at_max_seg_rounds = seg_rounds
      }
    }
    if seg_hit_boundary {
      break
    }
    running_all_amp = step_all_amp
    running_any_sens = step_any_sens
    let mut seg_has_kv = false
    for k in 0..<pchars.length() {
      if pchars[k] == '=' {
        if k > 0 {
          seg_has_kv = true
        }
        break
      }
    }
    running_prev_kv = running_prev_kv && seg_has_kv
    cur_sep = next_sep
  }
  if !found_at {
    return (raw_sep, false, saw_pct)
  }
  let benign_host = looks_like_benign_host_or_hostport(auth_prefix)
  let sens_unambiguous = at_any_sens &&
    (!string_has_colon(auth_prefix) || at_domain_benign)
  let is_benign_separate = prefix_rounds <= 1 &&
    at_max_seg_rounds <= 1 &&
    at_all_amp &&
    at_all_kv &&
    benign_host &&
    (at_domain_benign || sens_unambiguous)
  if is_benign_separate {
    return (raw_sep, false, saw_pct)
  }
  (at_seg_end, at_any_sens, saw_pct)
}

///|
/// Scan forward from `val_start` across decode rounds `0..=4` to bridge `;` or `&`
/// inside an unencoded or partially percent-encoded nested URI's userinfo while never
/// allowing later decode rounds to erase an earlier round's `@` and never swallowing
/// an unambiguous separate sensitive query parameter.
/// Returns `(sep, force_full_redact)`.
fn find_param_value_end(
  chars : Array[Char],
  val_start : Int32,
  raw_sep : Int32,
  end : Int32,
  ops_budget : Array[Int32],
) -> (Int32, Bool) {
  if raw_sep >= end {
    return (end, false)
  }
  let (sep0, full0, saw_pct0) = find_param_value_end_at_round(
    chars, val_start, raw_sep, end, 0, ops_budget,
  )
  if uri_budget_exhausted(ops_budget) {
    return (end, true)
  }
  let mut best_sep = sep0
  let mut force_full = full0
  if saw_pct0 {
    for r in 1..<=4 {
      let (sepr, fullr, _) = find_param_value_end_at_round(
        chars, val_start, raw_sep, end, r, ops_budget,
      )
      if uri_budget_exhausted(ops_budget) {
        return (end, true)
      }
      if sepr > best_sep {
        best_sep = sepr
      }
      if fullr {
        force_full = true
      }
    }
  }
  (best_sep, force_full)
}

///|
/// Check whether any percent-decoded candidate (up to 4 rounds, case-preserving) of
/// `val_str` reveals a URI with credentials, hidden sensitive query/fragment parameters,
/// or exceeds decode/recursion/operation budgets.
/// Returns `true` when the caller should fail closed and redact the entire value to `***`.
fn encoded_value_hides_credentials(
  val_str : String,
  depth_left : Int32,
  ops_budget : Array[Int32],
) -> Bool {
  if !string_has_percent(val_str) {
    return false
  }
  let mut decoded = val_str
  let mut changed_last = false
  for _ in 0..<4 {
    if !uri_charge_ops(ops_budget, 1 + decoded.length() / 32) {
      return true
    }
    let (next, chg) = percent_decode_ascii_once(decoded)
    changed_last = chg
    if !chg {
      break
    }
    decoded = next
    let is_uri = looks_like_uri(decoded)
    if is_uri {
      if depth_left <= 0 {
        return true
      }
      let (_, sub_changed) = redact_uri_credentials_depth(
        decoded,
        depth_left - 1,
        ops_budget,
      )
      if sub_changed || uri_budget_exhausted(ops_budget) {
        return true
      }
    }
    // Complementary (non-mutually-exclusive) parameter check:
    // - For non-URI decoded candidates: inspect `?k=v`, `#k=v`, or bare `k=v` (including
    //   sensitive params whose values are URLs such as `token=https://secret.example/p`).
    // - For URI-shaped decoded candidates: also inspect any `&`/`;`-delimited trailing
    //   parameters appearing before `?`/`#` (e.g. `https://host/p%26token=https://...`).
    let dchars : Array[Char] = []
    for c in decoded {
      dchars.push(c)
    }
    if is_uri {
      let mut sep_before_q : Int32 = -1
      for idx in 0..<dchars.length() {
        let c = dchars[idx]
        if c == '?' || c == '#' {
          break
        }
        if c == '&' || c == ';' {
          sep_before_q = idx
          break
        }
      }
      if sep_before_q >= 0 {
        let probe = StringBuilder()
        if redact_uri_params_slice(
            dchars,
            sep_before_q + 1,
            dchars.length(),
            depth_left - 1,
            ops_budget,
            probe,
          ) ||
          uri_budget_exhausted(ops_budget) {
          return true
        }
      }
    } else {
      let mut delim_idx : Int32 = -1
      let mut eq_idx : Int32 = -1
      for idx in 0..<dchars.length() {
        let c = dchars[idx]
        if delim_idx < 0 && (c == '?' || c == '#') {
          delim_idx = idx
        }
        if eq_idx < 0 && c == '=' {
          eq_idx = idx
        }
      }
      if delim_idx >= 0 || eq_idx >= 0 {
        if depth_left <= 0 {
          return true
        }
        let scan_start = if delim_idx >= 0 && (eq_idx < 0 || delim_idx < eq_idx) {
          delim_idx + 1
        } else {
          0
        }
        let probe = StringBuilder()
        if redact_uri_params_slice(
            dchars,
            scan_start,
            dchars.length(),
            depth_left - 1,
            ops_budget,
            probe,
          ) ||
          uri_budget_exhausted(ops_budget) {
          return true
        }
      }
    }
  }
  // Unconditionally fail closed if the value STILL mutates on a 5th decode pass
  // (5x+ nested encoding of a full URI or arbitrary obfuscated payload).
  if changed_last {
    if !uri_charge_ops(ops_budget, 1 + decoded.length() / 32) {
      return true
    }
    let (_, still_changing) = percent_decode_ascii_once(decoded)
    if still_changing {
      return true
    }
  }
  false
}

///|
/// Scrub `&`- and `;`-delimited key=value pairs (and bare embedded URI/encoded tokens)
/// in a query or fragment slice, preserving exact original delimiters and enforcing
/// unified `depth_left` and `ops_budget` fail-closed bounds across all recursive paths.
fn redact_uri_params_slice(
  chars : Array[Char],
  start : Int32,
  end : Int32,
  depth_left : Int32,
  ops_budget : Array[Int32],
  out : StringBuilder,
) -> Bool {
  let mut redacted = false
  let mut cur = start
  while cur < end {
    if !uri_charge_ops(ops_budget, 1) {
      out.write_string("***")
      return true
    }
    let mut raw_sep = cur
    while raw_sep < end && chars[raw_sep] != '&' && chars[raw_sep] != ';' {
      raw_sep += 1
    }
    let mut eq = cur
    while eq < raw_sep && chars[eq] != '=' {
      eq += 1
    }
    let has_eq = eq < raw_sep
    // Identify bare URI segments BEFORE `key=value` splitting so bare URIs carrying
    // `?x=1` or bridged `;word@host` are never misclassified as outer `key=value` params.
    let head_end = if has_eq { eq } else { raw_sep }
    let head_str = chars_slice_to_string(chars, cur, head_end)
    let (head_is_uri, head_fail_closed) = starts_with_uri_authority_bounded(
      head_str, ops_budget,
    )
    let is_kv_param = has_eq && !head_is_uri && !head_fail_closed
    let (sep, bridge_force_full) = if is_kv_param {
      find_param_value_end(chars, eq + 1, raw_sep, end, ops_budget)
    } else {
      find_param_value_end(chars, cur, raw_sep, end, ops_budget)
    }
    // Monotonicity guard: bridging may ONLY strengthen protection; if the bridged tail
    // `raw_sep + 1 .. sep` would itself redact anything as un-bridged params, fail closed
    // over the entire bridged span so no suffix of a sensitive parameter can ever leak.
    let mut force_full = head_fail_closed || bridge_force_full
    if !force_full && sep > raw_sep {
      if depth_left <= 0 {
        force_full = true
      } else {
        let probe = StringBuilder()
        if redact_uri_params_slice(
            chars,
            raw_sep + 1,
            sep,
            depth_left - 1,
            ops_budget,
            probe,
          ) ||
          uri_budget_exhausted(ops_budget) {
          force_full = true
        }
      }
    }
    if uri_budget_exhausted(ops_budget) {
      if is_kv_param {
        for k in cur..<eq {
          out.write_char(chars[k])
        }
        out.write_string("=***")
      } else {
        out.write_string("***")
      }
      return true
    }
    if is_kv_param {
      // If `chars[cur..<eq]` itself contains `?` or `#` (e.g. `route?token=SECRET` or
      // `token%3DSECRET?env=prod`), first ensure decoding the full segment does not hide
      // credentials before the delimiter, then scan nested parameters after it.
      let mut key_q : Int32 = -1
      for k in cur..<eq {
        if chars[k] == '?' || chars[k] == '#' {
          key_q = k
          break
        }
      }
      if key_q >= 0 {
        let seg_full = chars_slice_to_string(chars, cur, sep)
        if force_full ||
          (
            string_has_percent(seg_full) &&
            encoded_value_hides_credentials(seg_full, depth_left, ops_budget)
          ) {
          redacted = true
          out.write_string("***")
        } else if depth_left <= 0 {
          redacted = true
          for k in cur..<=key_q {
            out.write_char(chars[k])
          }
          out.write_string("***")
        } else {
          let tail_sb = StringBuilder()
          if redact_uri_params_slice(
              chars,
              key_q + 1,
              sep,
              depth_left - 1,
              ops_budget,
              tail_sb,
            ) {
            redacted = true
            for k in cur..<=key_q {
              out.write_char(chars[k])
            }
            out.write_string(tail_sb.to_string())
          } else {
            for k in cur..<sep {
              out.write_char(chars[k])
            }
          }
        }
      } else {
        let key_str = chars_slice_to_string(chars, cur, eq)
        if force_full || is_sensitive_query_param(key_str, ops_budget) {
          redacted = true
          out.write_string(key_str)
          out.write_string("=***")
        } else if string_has_percent(key_str) &&
          encoded_value_hides_credentials(
            chars_slice_to_string(chars, cur, sep),
            depth_left,
            ops_budget,
          ) {
          // Encoded structural separator inside the key (e.g. `route%3Ftoken=SECRET`,
          // `route%23token=SECRET`, `a%26token=SECRET`): fail closed over the segment.
          redacted = true
          out.write_string("***")
        } else {
          let val_str = chars_slice_to_string(chars, eq + 1, sep)
          if looks_like_uri(val_str) {
            if depth_left <= 0 {
              // Fail closed when nested URI recursion budget is exhausted.
              redacted = true
              out.write_string(key_str)
              out.write_string("=***")
            } else if encoded_value_hides_credentials(
                val_str, depth_left, ops_budget,
              ) {
              // Decoded form hides encoded credentials (e.g. `https://host/p%3Ftoken%3DSECRET`):
              // fail closed by redacting the entire value to `***`.
              redacted = true
              out.write_string(key_str)
              out.write_string("=***")
            } else {
              let (sub_red, sub_changed) = redact_uri_credentials_depth(
                val_str,
                depth_left - 1,
                ops_budget,
              )
              if sub_changed || uri_budget_exhausted(ops_budget) {
                redacted = true
              }
              out.write_string(key_str)
              out.write_char('=')
              out.write_string(sub_red)
            }
          } else if encoded_value_hides_credentials(
              val_str, depth_left, ops_budget,
            ) {
            redacted = true
            out.write_string(key_str)
            out.write_string("=***")
          } else {
            // Also check unencoded non-URI values containing `?k=v` or `#k=v`,
            // consuming `depth_left - 1` and failing closed to `***` when depth budget is exhausted.
            let mut val_q : Int32 = -1
            for k in (eq + 1)..<sep {
              if chars[k] == '?' || chars[k] == '#' {
                val_q = k
                break
              }
            }
            if val_q >= 0 {
              if depth_left <= 0 {
                redacted = true
                out.write_string(key_str)
                out.write_string("=***")
              } else {
                let tail_sb = StringBuilder()
                if redact_uri_params_slice(
                    chars,
                    val_q + 1,
                    sep,
                    depth_left - 1,
                    ops_budget,
                    tail_sb,
                  ) {
                  redacted = true
                  out.write_string(key_str)
                  out.write_char('=')
                  for k in (eq + 1)..<=val_q {
                    out.write_char(chars[k])
                  }
                  out.write_string(tail_sb.to_string())
                } else {
                  for k in cur..<sep {
                    out.write_char(chars[k])
                  }
                }
              }
            } else {
              for k in cur..<sep {
                out.write_char(chars[k])
              }
            }
          }
        }
      }
    } else {
      // Bare segment (either no `=` or starts with a raw/encoded URI authority before `=`):
      // scrub via bounded URI redaction or fail closed when ambiguous/budget-exhausted.
      let bare_str = chars_slice_to_string(chars, cur, sep)
      if force_full {
        redacted = true
        out.write_string("***")
      } else if looks_like_uri(bare_str) {
        if depth_left <= 0 ||
          encoded_value_hides_credentials(bare_str, depth_left, ops_budget) {
          redacted = true
          out.write_string("***")
        } else {
          let (sub_red, sub_changed) = redact_uri_credentials_depth(
            bare_str,
            depth_left - 1,
            ops_budget,
          )
          if sub_changed || uri_budget_exhausted(ops_budget) {
            redacted = true
          }
          out.write_string(sub_red)
        }
      } else if encoded_value_hides_credentials(
          bare_str, depth_left, ops_budget,
        ) {
        redacted = true
        out.write_string("***")
      } else {
        for k in cur..<sep {
          out.write_char(chars[k])
        }
      }
    }
    if sep < end {
      out.write_char(chars[sep])
      cur = sep + 1
    } else {
      cur = end
    }
  }
  redacted
}

///|
fn redact_uri_credentials_depth(
  raw_path : String,
  depth_left : Int32,
  ops_budget : Array[Int32],
) -> (String, Bool) {
  let chars : Array[Char] = []
  for ch in raw_path {
    chars.push(ch)
  }
  let n = chars.length()
  let auth_start = find_uri_authority_start(chars)
  if auth_start < 0 {
    return (raw_path, false)
  }
  if !uri_charge_ops(ops_budget, 1 + n / 64) {
    return ("***", true)
  }
  let mut redacted = false

  // 1. Redact userinfo inside authority (`scheme://user:pass@host` or `//user:pass@host`)
  let after_userinfo : Array[Char] = []
  let mut auth_end = n
  let mut last_at = -1
  let mut j = auth_start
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
  if last_at >= auth_start && last_at < auth_end {
    redacted = true
    for k in 0..<auth_start {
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

  // 2. Establish `#fragment` boundary FIRST, then `?query` strictly before `#`
  let m = after_userinfo.length()
  let mut hash_pos = m
  for idx in 0..<m {
    if after_userinfo[idx] == '#' {
      hash_pos = idx
      break
    }
  }
  let mut q_pos = -1
  for idx in 0..<hash_pos {
    if after_userinfo[idx] == '?' {
      q_pos = idx
      break
    }
  }

  if q_pos < 0 && hash_pos == m {
    if !redacted {
      return (raw_path, false)
    }
    let sb = StringBuilder()
    for c in after_userinfo {
      sb.write_char(c)
    }
    return (sb.to_string(), true)
  }

  let sb = StringBuilder()
  if q_pos >= 0 {
    for idx in 0..<=q_pos {
      sb.write_char(after_userinfo[idx])
    }
    if redact_uri_params_slice(
        after_userinfo,
        q_pos + 1,
        hash_pos,
        depth_left,
        ops_budget,
        sb,
      ) {
      redacted = true
    }
  } else {
    for idx in 0..<hash_pos {
      sb.write_char(after_userinfo[idx])
    }
  }

  // 3. Redact sensitive parameters inside `#fragment`:
  //    Treat `#prefix?params` as a SPA hash-route ONLY when `prefix` contains no `=`, `&`, or `;`;
  //    otherwise scan the entire fragment from `frag_start` so `#access_token=SECRET&next=https://a/?x=1`
  //    and `#token=SECRET?x=1` cannot bypass redaction via a trailing `?`.
  if hash_pos < m {
    sb.write_char('#')
    let frag_start = hash_pos + 1
    let mut frag_q = -1
    let mut prefix_has_param_syntax = false
    for idx in frag_start..<m {
      let c = after_userinfo[idx]
      if c == '?' {
        frag_q = idx
        break
      }
      if c == '=' || c == '&' || c == ';' {
        prefix_has_param_syntax = true
      }
    }
    let frag_prefix_unsafe = if frag_q >= 0 && !prefix_has_param_syntax {
      let prefix_str = chars_slice_to_string(after_userinfo, frag_start, frag_q)
      let (is_uri, fail_closed) = starts_with_uri_authority_bounded(
        prefix_str, ops_budget,
      )
      is_uri ||
      fail_closed ||
      (
        string_has_percent(prefix_str) &&
        encoded_value_hides_credentials(prefix_str, depth_left, ops_budget)
      )
    } else {
      false
    }
    if frag_q >= 0 && !prefix_has_param_syntax && !frag_prefix_unsafe {
      for idx in frag_start..<=frag_q {
        sb.write_char(after_userinfo[idx])
      }
      if redact_uri_params_slice(
          after_userinfo,
          frag_q + 1,
          m,
          depth_left,
          ops_budget,
          sb,
        ) {
        redacted = true
      }
    } else if redact_uri_params_slice(
        after_userinfo, frag_start, m, depth_left, ops_budget, sb,
      ) {
      redacted = true
    }
  }

  if !redacted {
    (raw_path, false)
  } else {
    (sb.to_string(), true)
  }
}

///|
/// Redact embedded URI userinfo (`scheme://user:pass@host/...` or `//user:pass@host/...`
/// -> `...***@host/...`) and sensitive query/fragment credentials (supporting `&`/`;`
/// separators, multi-round percent-encoded parameter names, `-`/`_` normalization,
/// AWS/GCS/Azure/OSS/COS signed URL fields, and fail-closed nested URI scrubbing).
/// Returns `(redacted_path, was_redacted)`. Local file paths without URI authority
/// are returned unchanged.
pub fn redact_uri_credentials(raw_path : String) -> (String, Bool) {
  redact_uri_credentials_depth(raw_path, URI_REDACT_MAX_DEPTH, [0])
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
/// Parse a negated integer literal magnitude (`-raw`) across decimal, `0x`/`0X`,
/// `0b`/`0B`, and `0o`/`0O` with `_` separators, supporting the exact `Int64::MIN`
/// boundary (`-9223372036854775808` / `-0x8000000000000000` / `-0o1000000000000000000000`
/// / `-0b1000...0`).
fn parse_neg_int64_literal(raw : String) -> Int64? {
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
  let mut start = 0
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
  let min_i64 : Int64 = -9223372036854775808L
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
    if acc < (min_i64 + digit) / base {
      return None
    }
    acc = acc * base - digit
  }
  Some(acc)
}

///|
/// Evaluate an RQ expression as a static signed 64-bit integer (`_`, `0x`/`0b`/`0o`,
/// decimal, unary `+`/`-`, and full-radix `Int64::MIN` boundary), iteratively bounded
/// against malformed deep unary chains.
/// Shared between RQ pipeline analysis, semantic resolution, and SQL expression lowering.
pub fn eval_const_int64(expr : Expr) -> Int64? {
  let ops : Array[Bool] = [] // true = Neg, false = Pos
  let mut cur = expr
  let mut steps : Int32 = 0
  while true {
    match cur.kind {
      Unary(Pos, inner) => {
        steps += 1
        if steps > 512 {
          return None
        }
        ops.push(false)
        cur = inner
      }
      Unary(Neg, inner) => {
        steps += 1
        if steps > 512 {
          return None
        }
        ops.push(true)
        cur = inner
      }
      Literal(Int(raw)) => {
        let mut idx = ops.length() - 1
        let mut val : Int64 = if idx >= 0 && ops[idx] {
          idx -= 1
          match parse_neg_int64_literal(raw) {
            Some(v) => v
            None => return None
          }
        } else {
          match parse_uint64_literal(raw) {
            Some(v) => v
            None => return None
          }
        }
        while idx >= 0 {
          if ops[idx] {
            if val == -9223372036854775808L {
              return None
            }
            val = -val
          }
          idx -= 1
        }
        return Some(val)
      }
      _ => return None
    }
  }
  None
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
/// Iterative (O(1) host call stack, O(V+E)) check whether `decl` or any upstream
/// `TableDecl` contains a window compute or partitioned `take`.
fn decl_has_window_inner_rq(
  query : Query,
  decl : TableDecl,
  visited : Map[Int32, Bool],
) -> Bool {
  let stack : Array[TableDecl] = [decl]
  while !stack.is_empty() {
    match stack.pop() {
      None => break
      Some(cur) => {
        if visited.contains(cur.id) {
          continue
        }
        visited.set(cur.id, true)
        if cur.relation.kind is Pipeline(trs) {
          for tr in trs {
            match tr {
              From(tref) | Join(_, tref, _, _) | SetOp(_, tref, _, _) =>
                if !visited.contains(tref.source) &&
                  query.table_decl(tref.source) is Some(up) {
                  stack.push(up)
                }
              Compute(comp) if comp.window is Some(_) => return true
              Take(take) if !take.partition.is_empty() => return true
              _ => ()
            }
          }
        }
      }
    }
  }
  false
}

///|
/// Iterative (O(1) host call stack) check whether `decl` or its `From`-chain
/// carries a trailing untaken `sort`.
fn decl_has_trailing_untaken_sort_inner_rq(
  query : Query,
  decl : TableDecl,
  visited : Map[Int32, Bool],
) -> Bool {
  let mut cur_opt : TableDecl? = Some(decl)
  while cur_opt is Some(cur) {
    if visited.contains(cur.id) {
      return false
    }
    visited.set(cur.id, true)
    match cur.relation.kind {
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
          if trs[0] is From(inner_tref) {
            cur_opt = query.table_decl(inner_tref.source)
            continue
          }
        }
        return false
      }
      _ => return false
    }
  }
  false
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
fn decl_inner_shadows_extra_rq(
  query : Query,
  decl : TableDecl,
  extra_single_names : Map[String, Bool],
  shadows_memo : Map[Int32, Bool]?,
) -> Bool {
  if shadows_memo is Some(memo) {
    match memo.get(decl.id) {
      Some(v) => return v
      None => ()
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
  let mut found = false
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
          found = true
          break
        }
      }
      if found {
        break
      }
    }
  }
  if shadows_memo is Some(memo) {
    memo.set(decl.id, found)
  }
  found
}

///|
fn open_consumer_must_inline_decl_rq(
  query : Query,
  decl : TableDecl,
  tref : TableRef,
  transforms : Array[Transform],
  decl_has_win : Bool,
  shadows_memo : Map[Int32, Bool]?,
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
  if decl_has_win {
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
  if decl_inner_shadows_extra_rq(query, decl, extra_single_names, shadows_memo) {
    return true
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
  if decl_has_trailing_untaken_sort_inner_rq(query, decl, Map([])) {
    return true
  }
  if !decl_has_wildcard_and_singles_rq(decl) {
    return false
  }
  if !consumer_is_open {
    return true
  }
  let has_win = decl_has_window_inner_rq(query, decl, Map([]))
  if has_win {
    return true
  }
  open_consumer_must_inline_decl_rq(query, decl, tref, transforms, false, None)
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
/// Budget-bounded iterative variant of `decl_has_window_inner_rq` with shared per-query memo
/// (memoizing both `true` ancestor paths and `false` closed subgraphs) so neither window-free
/// nor windowed open-table chains can degrade to quadratic O(N^2) runtime.
fn decl_has_window_budgeted_rq(
  query : Query,
  decl : TableDecl,
  memo : Map[Int32, Bool],
  budget_ref : Array[Int32],
  visits_ref : Array[Int32],
) -> (Bool, Bool) {
  match memo.get(decl.id) {
    Some(v) => return (v, true)
    None => ()
  }
  let visited : Map[Int32, Bool] = Map([])
  let visited_ids : Array[Int32] = []
  let parent : Map[Int32, Int32] = Map([])
  let mark_ancestors_true = fn(start_id : Int32) -> Unit {
    let mut p = start_id
    while true {
      memo.set(p, true)
      match parent.get(p) {
        Some(prev) if prev != p => p = prev
        _ => break
      }
    }
  }
  let stack : Array[TableDecl] = [decl]
  while !stack.is_empty() {
    match stack.pop() {
      None => break
      Some(cur) => {
        if visited.contains(cur.id) {
          continue
        }
        if !rq_charge_steps(budget_ref, 1) {
          return (false, false)
        }
        visits_ref[0] += 1
        match memo.get(cur.id) {
          Some(true) => {
            mark_ancestors_true(cur.id)
            return (true, true)
          }
          Some(false) => {
            visited.set(cur.id, true)
            continue
          }
          None => ()
        }
        visited.set(cur.id, true)
        visited_ids.push(cur.id)
        if cur.relation.kind is Pipeline(trs) {
          for tr in trs {
            match tr {
              From(tref) | Join(_, tref, _, _) | SetOp(_, tref, _, _) =>
                if !visited.contains(tref.source) &&
                  query.table_decl(tref.source) is Some(up) {
                  if up.id != decl.id && !parent.contains(up.id) {
                    parent.set(up.id, cur.id)
                  }
                  stack.push(up)
                }
              Compute(comp) if comp.window is Some(_) => {
                mark_ancestors_true(cur.id)
                return (true, true)
              }
              Take(take) if !take.partition.is_empty() => {
                mark_ancestors_true(cur.id)
                return (true, true)
              }
              _ => ()
            }
          }
        }
      }
    }
  }
  // Every visited node in the closed component had no window; memoize all as `false`.
  for vid in visited_ids {
    memo.set(vid, false)
  }
  (false, true)
}

///|
/// Budget-bounded iterative variant of `decl_has_trailing_untaken_sort_inner_rq` with shared per-query memo.
fn decl_has_trailing_sort_budgeted_rq(
  query : Query,
  decl : TableDecl,
  memo : Map[Int32, Bool],
  budget_ref : Array[Int32],
  visits_ref : Array[Int32],
) -> (Bool, Bool) {
  match memo.get(decl.id) {
    Some(v) => return (v, true)
    None => ()
  }
  let visited : Map[Int32, Bool] = Map([])
  let chain : Array[Int32] = []
  let mut cur_opt : TableDecl? = Some(decl)
  let mut found = false
  while cur_opt is Some(cur) {
    match memo.get(cur.id) {
      Some(v) => {
        found = v
        break
      }
      None => ()
    }
    if visited.contains(cur.id) {
      found = false
      break
    }
    if !rq_charge_steps(budget_ref, 1) {
      return (false, false)
    }
    visits_ref[0] += 1
    visited.set(cur.id, true)
    chain.push(cur.id)
    match cur.relation.kind {
      Pipeline(trs) => {
        if trs.length() < 2 {
          found = false
          break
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
          found = true
          break
        }
        if !has_active_sort && !stage_has_take && !saw_aggregate {
          if trs[0] is From(inner_tref) {
            cur_opt = query.table_decl(inner_tref.source)
            continue
          }
        }
        found = false
        break
      }
      _ => {
        found = false
        break
      }
    }
  }
  for cid in chain {
    memo.set(cid, found)
  }
  (found, true)
}

///|
fn should_inline_from_table_decl_budgeted(
  query : Query,
  decl : TableDecl,
  tref : TableRef,
  transforms : Array[Transform],
  has_win_memo : Map[Int32, Bool],
  has_sort_memo : Map[Int32, Bool],
  shadows_memo : Map[Int32, Bool],
  budget_ref : Array[Int32],
  win_visits_ref : Array[Int32],
  sort_visits_ref : Array[Int32],
) -> (Bool, Bool) {
  let consumer_is_open = downstream_selects_tref_wildcard_rq(
    query, transforms, 1, tref,
  )
  let (must_inline_for_sort, ok_sort) = decl_has_trailing_sort_budgeted_rq(
    query, decl, has_sort_memo, budget_ref, sort_visits_ref,
  )
  if !ok_sort {
    return (false, false)
  }
  if must_inline_for_sort {
    return (true, true)
  }
  if !decl_has_wildcard_and_singles_rq(decl) {
    return (false, true)
  }
  if !consumer_is_open {
    return (true, true)
  }
  let (has_win, ok_win) = decl_has_window_budgeted_rq(
    query, decl, has_win_memo, budget_ref, win_visits_ref,
  )
  if !ok_win {
    return (false, false)
  }
  if has_win {
    return (true, true)
  }
  (
    open_consumer_must_inline_decl_rq(
      query,
      decl,
      tref,
      transforms,
      false,
      Some(shadows_memo),
    ),
    true,
  )
}

///|
fn inline_pipeline_from_decls_rq(
  query : Query,
  raw_transforms : Array[Transform],
  owner_tid : Int32?,
  has_win_memo : Map[Int32, Bool],
  has_sort_memo : Map[Int32, Bool],
  shadows_memo : Map[Int32, Bool],
  budget_ref : Array[Int32],
  win_visits_ref : Array[Int32],
  sort_visits_ref : Array[Int32],
) -> (Array[Transform], Bool) {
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
    let (should_inline, ok_check) = should_inline_from_table_decl_budgeted(
      query, decl, tref, transforms, has_win_memo, has_sort_memo, shadows_memo, budget_ref,
      win_visits_ref, sort_visits_ref,
    )
    if !ok_check {
      return ([], false)
    }
    if !should_inline {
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
    if !rq_charge_steps(budget_ref, inner_trs.length() + transforms.length()) {
      return ([], false)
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
  if steps > 0 && !rq_transforms_within_budget(transforms, [0]) {
    return ([], false)
  }
  (transforms, true)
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
  let out : Map[Int32, Array[Int32]] = Map([])
  if !rq_transforms_within_budget(transforms, [0]) {
    return out
  }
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
const RQ_HARD_MAX_DEPTH : Int32 = 512

///|
const RQ_HARD_MAX_TRAVERSAL_STEPS : Int32 = 500_000

///|
fn rq_charge_steps(steps_ref : Array[Int32], count : Int32) -> Bool {
  if count <= 0 {
    return true
  }
  if count > RQ_HARD_MAX_TRAVERSAL_STEPS - steps_ref[0] {
    steps_ref[0] = RQ_HARD_MAX_TRAVERSAL_STEPS + 1
    return false
  }
  steps_ref[0] += count
  true
}

///|
fn rq_expr_within_budget(root : Expr, steps_ref : Array[Int32]) -> Bool {
  if !rq_charge_steps(steps_ref, 1) {
    return false
  }
  let stack : Array[(Expr, Int32)] = [(root, 1)]
  let push_expr = fn(e : Expr, d : Int32) -> Bool {
    if d > RQ_HARD_MAX_DEPTH || !rq_charge_steps(steps_ref, 1) {
      return false
    }
    stack.push((e, d))
    true
  }
  while !stack.is_empty() {
    match stack.pop() {
      None => break
      Some((expr, d)) => {
        if d > RQ_HARD_MAX_DEPTH {
          return false
        }
        match expr.kind {
          ColumnRef(_) | Literal(_) | Param(_) => ()
          Unary(_, inner) | Cast(inner, _) =>
            if !push_expr(inner, d + 1) {
              return false
            }
          Binary(_, l, r) =>
            if !push_expr(r, d + 1) || !push_expr(l, d + 1) {
              return false
            }
          BuiltinCall(_, args) | Array(args) => {
            let mut i = args.length() - 1
            while i >= 0 {
              if !push_expr(args[i], d + 1) {
                return false
              }
              i -= 1
            }
          }
          Case(branches, otherwise) => {
            if otherwise is Some(o) && !push_expr(o, d + 1) {
              return false
            }
            for br in branches {
              if !push_expr(br.1, d + 1) || !push_expr(br.0, d + 1) {
                return false
              }
            }
          }
          SString(parts) | FString(parts) =>
            for part in parts {
              match part {
                Literal(_) => if !rq_charge_steps(steps_ref, 1) { return false }
                Expr(inner, _) => if !push_expr(inner, d + 1) { return false }
              }
            }
          Range(s_opt, e_opt) => {
            if e_opt is Some(e) && !push_expr(e, d + 1) {
              return false
            }
            if s_opt is Some(s) && !push_expr(s, d + 1) {
              return false
            }
          }
        }
      }
    }
  }
  true
}

///|
fn rq_transforms_within_budget(
  transforms : Array[Transform],
  steps_ref : Array[Int32],
) -> Bool {
  for tr in transforms {
    if !rq_charge_steps(steps_ref, 1) {
      return false
    }
    match tr {
      Compute(comp) => {
        if !rq_expr_within_budget(comp.expr, steps_ref) {
          return false
        }
        if comp.window is Some(win) {
          if !rq_charge_steps(
              steps_ref,
              win.partition.length() + win.sort.length(),
            ) {
            return false
          }
          if win.frame is Some(fr) {
            if fr.start is Some(s) && !rq_expr_within_budget(s, steps_ref) {
              return false
            }
            if fr.end is Some(e) && !rq_expr_within_budget(e, steps_ref) {
              return false
            }
          }
        }
      }
      Filter(pred) =>
        if !rq_expr_within_budget(pred, steps_ref) {
          return false
        }
      Take(tk) => {
        if !rq_charge_steps(steps_ref, tk.partition.length() + tk.sort.length()) {
          return false
        }
        if tk.range_start is Some(s) && !rq_expr_within_budget(s, steps_ref) {
          return false
        }
        if tk.range_end is Some(e) && !rq_expr_within_budget(e, steps_ref) {
          return false
        }
      }
      Join(_, right_tref, cond, _) =>
        if !rq_charge_steps(steps_ref, right_tref.columns.length()) ||
          !rq_expr_within_budget(cond, steps_ref) {
          return false
        }
      From(tref) =>
        if !rq_charge_steps(steps_ref, tref.columns.length()) {
          return false
        }
      Select(cids) =>
        if !rq_charge_steps(steps_ref, cids.length()) {
          return false
        }
      Aggregate(part_cids, agg_cids) =>
        if !rq_charge_steps(steps_ref, part_cids.length() + agg_cids.length()) {
          return false
        }
      Sort(sorts) =>
        if !rq_charge_steps(steps_ref, sorts.length()) {
          return false
        }
      SetOp(_, bottom_tref, mapping, _) =>
        if !rq_charge_steps(
            steps_ref,
            bottom_tref.columns.length() + mapping.length(),
          ) {
          return false
        }
    }
  }
  true
}

///|
fn rq_relation_within_budget(rel : Relation, steps_ref : Array[Int32]) -> Bool {
  if !rq_charge_steps(steps_ref, 1 + rel.columns.length()) {
    return false
  }
  match rel.kind {
    ExternRef(_) => true
    Literal(_, rows) => {
      for row in rows {
        if !rq_charge_steps(steps_ref, 1) {
          return false
        }
        for cell in row {
          if !rq_expr_within_budget(cell, steps_ref) {
            return false
          }
        }
      }
      true
    }
    SString(parts) => {
      for part in parts {
        if !rq_charge_steps(steps_ref, 1) {
          return false
        }
        if part is Expr(inner, _) && !rq_expr_within_budget(inner, steps_ref) {
          return false
        }
      }
      true
    }
    Pipeline(transforms) => rq_transforms_within_budget(transforms, steps_ref)
    Loop(initial, self_ref, transforms) =>
      rq_charge_steps(
        steps_ref,
        initial.columns.length() + self_ref.columns.length(),
      ) &&
      rq_transforms_within_budget(transforms, steps_ref)
  }
}

///|
/// Non-recursive structural height (`<= 512`) and cumulative node budget (`<= 500,000`)
/// precheck for direct-IR `@rq.Query` entrypoints inside `rq`.
fn rq_query_within_budget(query : Query) -> Bool {
  let steps_ref : Array[Int32] = [0]
  if !rq_relation_within_budget(query.relation, steps_ref) {
    return false
  }
  for tbl in query.tables {
    if !rq_relation_within_budget(tbl.relation, steps_ref) {
      return false
    }
  }
  for col in query.columns {
    if !rq_charge_steps(steps_ref, 1) {
      return false
    }
    if col.origin is Computed(expr, _) &&
      !rq_expr_within_budget(expr, steps_ref) {
      return false
    }
  }
  true
}

///|
/// Inspect all reachable structured file sources (`std.read_csv`, `std.read_parquet`,
/// `std.read_json`) in `query`. Unreachable dead `TableDecl`s and arbitrary raw
/// `s"..."` relations are excluded. Returns `[]` if a hand-crafted `Query` exceeds
/// structural safety budgets (`512` depth / `500,000` nodes).
pub fn inspect_file_sources(
  query : Query,
) -> Array[(Int32?, String?, ReadFileSpec)] {
  if !rq_query_within_budget(query) {
    return []
  }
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
/// Package-private instrumented entry point for `inspect_rank_execution_deps` returning
/// `(deps, window_table_visits, sort_table_visits, inline_overflow)` so whitebox tests
/// directly verify strictly linear O(N) table visits across open-table chains.
fn inspect_rank_execution_deps_counted(
  query : Query,
) -> (Array[RankExecutionDep], Int32, Int32, Bool) {
  if !rq_query_within_budget(query) {
    return ([], 0, 0, true)
  }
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
  let inline_budget : Array[Int32] = [0]
  let has_win_memo : Map[Int32, Bool] = Map([])
  let has_sort_memo : Map[Int32, Bool] = Map([])
  let shadows_memo : Map[Int32, Bool] = Map([])
  let win_visits_ref : Array[Int32] = [0]
  let sort_visits_ref : Array[Int32] = [0]
  let mut inline_overflow = false
  let record_relation = fn(tid_opt : Int32?, rel : Relation) -> Unit {
    if inline_overflow {
      return
    }
    match rel.kind {
      Pipeline(raw_trs) => {
        let (inlined, ok) = inline_pipeline_from_decls_rq(
          query, raw_trs, tid_opt, has_win_memo, has_sort_memo, shadows_memo, inline_budget,
          win_visits_ref, sort_visits_ref,
        )
        if !ok {
          inline_overflow = true
          return
        }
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
        let (inlined_step, ok) = inline_pipeline_from_decls_rq(
          query, raw_step, tid_opt, has_win_memo, has_sort_memo, shadows_memo, inline_budget,
          win_visits_ref, sort_visits_ref,
        )
        if !ok {
          inline_overflow = true
          return
        }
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
  while !inline_overflow && p_idx < pending_tids.length() {
    let tid = pending_tids[p_idx]
    p_idx += 1
    if query.table_decl(tid) is Some(tbl) {
      record_relation(Some(tbl.id), tbl.relation)
    }
  }
  if inline_overflow {
    return ([], win_visits_ref[0], sort_visits_ref[0], true)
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
  (out, win_visits_ref[0], sort_visits_ref[0], false)
}

///|
/// Inspect all live `std.rank` / `std.rank_dense` nested-window execution dependencies
/// across materialized relations in `query`, applying the exact same dialect-independent
/// `From(TableDecl)` inlining + remapping as the SQL Anchor planner and also tracing
/// live `rank` operands across materialized CTE column boundaries.
/// Returns `[]` if a hand-crafted `Query` exceeds structural safety budgets (`512` depth / `500,000` nodes).
pub fn inspect_rank_execution_deps(query : Query) -> Array[RankExecutionDep] {
  inspect_rank_execution_deps_counted(query).0
}
