///|
/// One physical table entry in an optional closed schema catalog.
///
/// `path` is a structured sequence of path segments (`["shop", "orders"]` and
/// `["shop.orders"]` are distinct identities). `columns` is the complete,
/// ordered, closed list of visible business columns for that table.
#derive(Eq, Debug)
pub(all) struct TableSchema {
  path : Array[String]
  columns : Array[String]
}

///|
/// Construct a table schema entry from an explicit path and ordered column list.
pub fn TableSchema::new(
  path : Array[String],
  columns : Array[String],
) -> TableSchema {
  { path, columns, }
}

///|
/// Optional closed schema catalog supplied at compile time.
///
/// Tables absent from `tables` keep the historical OPEN wildcard behavior.
/// Supplying a catalog with zero tables is equivalent to not supplying one.
#derive(Eq, Debug)
pub(all) struct SchemaCatalog {
  tables : Array[TableSchema]
}

///|
/// Construct a schema catalog from explicit table entries.
pub fn SchemaCatalog::new(tables : Array[TableSchema]) -> SchemaCatalog {
  { tables, }
}

///|
/// Construct an empty schema catalog (identical to omitting schema input).
pub fn SchemaCatalog::empty() -> SchemaCatalog {
  { tables: [], }
}

///|
/// Resource limits validating a schema catalog.
#derive(Eq, Debug)
pub(all) struct SchemaLimits {
  max_tables : Int32
  max_columns_per_table : Int32
  max_total_columns : Int32
  max_identifier_bytes : Int32
  max_total_bytes : Int32
}

///|
/// Default deterministic limits for schema catalogs.
pub fn SchemaLimits::default() -> SchemaLimits {
  {
    max_tables: 256,
    max_columns_per_table: 1024,
    max_total_columns: 8192,
    max_identifier_bytes: 256,
    max_total_bytes: 1_048_576,
  }
}

///|
/// Dedicated schema-catalog validation error (`code_str() == "invalid_schema"`).
#derive(Eq, Debug)
pub(all) struct SchemaError {
  message : String
}

///|
/// Stable machine-readable classification for schema validation failures.
pub fn SchemaError::code_str(self : SchemaError) -> String {
  let _ = self
  "invalid_schema"
}

///|
fn schema_error(message : String) -> SchemaError {
  { message, }
}

///|
const SCHEMA_JSON_MAX_DEPTH : Int32 = 64

///|
fn schema_json_hex_value(ch : Char) -> Int32 {
  let code = ch.to_int()
  if code >= '0'.to_int() && code <= '9'.to_int() {
    code - '0'.to_int()
  } else if code >= 'a'.to_int() && code <= 'f'.to_int() {
    code - 'a'.to_int() + 10
  } else if code >= 'A'.to_int() && code <= 'F'.to_int() {
    code - 'A'.to_int() + 10
  } else {
    -1
  }
}

///|
priv struct SchemaJsonScan {
  chars : Array[Char]
  mut pos : Int32
  mut depth : Int32
}

///|
fn SchemaJsonScan::skip_ws(self : SchemaJsonScan) -> Unit {
  while self.pos < self.chars.length() {
    let ch = self.chars[self.pos]
    if ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n' {
      self.pos += 1
    } else {
      break
    }
  }
}

///|
fn SchemaJsonScan::decode_string(
  self : SchemaJsonScan,
) -> Result[String, SchemaError] {
  if self.pos >= self.chars.length() || self.chars[self.pos] != '"' {
    return Err(schema_error("invalid schema JSON: expected string"))
  }
  self.pos += 1
  let sb = StringBuilder()
  while self.pos < self.chars.length() {
    let ch = self.chars[self.pos]
    self.pos += 1
    if ch == '"' {
      return Ok(sb.to_string())
    }
    if ch != '\\' {
      sb.write_char(ch)
      continue
    }
    if self.pos >= self.chars.length() {
      return Err(schema_error("invalid schema JSON: unterminated escape"))
    }
    let esc = self.chars[self.pos]
    self.pos += 1
    match esc {
      '"' => sb.write_char('"')
      '\\' => sb.write_char('\\')
      '/' => sb.write_char('/')
      'b' => sb.write_char('\u{0008}')
      'f' => sb.write_char('\u{000C}')
      'n' => sb.write_char('\n')
      'r' => sb.write_char('\r')
      't' => sb.write_char('\t')
      'u' => {
        if self.pos + 4 > self.chars.length() {
          return Err(
            schema_error("invalid schema JSON: incomplete unicode escape"),
          )
        }
        let mut code = 0
        for k in 0..<4 {
          let h = schema_json_hex_value(self.chars[self.pos + k])
          if h < 0 {
            return Err(
              schema_error("invalid schema JSON: invalid unicode escape"),
            )
          }
          code = (code << 4) | h
        }
        self.pos += 4
        if code >= 0xD800 &&
          code <= 0xDBFF &&
          self.pos + 6 <= self.chars.length() &&
          self.chars[self.pos] == '\\' &&
          self.chars[self.pos + 1] == 'u' {
          let mut low = 0
          let mut ok = true
          for k in 0..<4 {
            let h = schema_json_hex_value(self.chars[self.pos + 2 + k])
            if h < 0 {
              ok = false
              break
            }
            low = (low << 4) | h
          }
          if ok && low >= 0xDC00 && low <= 0xDFFF {
            code = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00)
            self.pos += 6
          }
        }
        if code >= 0 && code <= 0x10FFFF && !(code >= 0xD800 && code <= 0xDFFF) {
          sb.write_char(code.unsafe_to_char())
        } else {
          sb.write_char('\u{FFFD}')
        }
      }
      _ =>
        return Err(schema_error("invalid schema JSON: invalid string escape"))
    }
  }
  Err(schema_error("invalid schema JSON: unterminated string"))
}

///|
fn SchemaJsonScan::check_value(
  self : SchemaJsonScan,
) -> Result[Unit, SchemaError] {
  self.skip_ws()
  if self.pos >= self.chars.length() {
    return Err(schema_error("invalid schema JSON: unexpected end of input"))
  }
  let ch = self.chars[self.pos]
  if ch == '{' {
    return self.check_object()
  }
  if ch == '[' {
    return self.check_array()
  }
  if ch == '"' {
    return match self.decode_string() {
      Ok(_) => Ok(())
      Err(e) => Err(e)
    }
  }
  let start = self.pos
  while self.pos < self.chars.length() {
    let c = self.chars[self.pos]
    if c == ' ' ||
      c == '\t' ||
      c == '\r' ||
      c == '\n' ||
      c == ',' ||
      c == ']' ||
      c == '}' {
      break
    }
    self.pos += 1
  }
  if self.pos == start {
    Err(schema_error("invalid schema JSON: expected value"))
  } else {
    Ok(())
  }
}

///|
fn SchemaJsonScan::check_object(
  self : SchemaJsonScan,
) -> Result[Unit, SchemaError] {
  self.depth += 1
  if self.depth > SCHEMA_JSON_MAX_DEPTH {
    return Err(
      schema_error(
        "schema JSON nesting depth exceeds limit of \{SCHEMA_JSON_MAX_DEPTH}",
      ),
    )
  }
  self.pos += 1
  self.skip_ws()
  if self.pos < self.chars.length() && self.chars[self.pos] == '}' {
    self.pos += 1
    self.depth -= 1
    return Ok(())
  }
  let seen : Map[String, Bool] = Map([])
  while true {
    self.skip_ws()
    if self.pos >= self.chars.length() || self.chars[self.pos] != '"' {
      return Err(schema_error("invalid schema JSON: expected object key"))
    }
    let key = match self.decode_string() {
      Ok(k) => k
      Err(e) => return Err(e)
    }
    if seen.contains(key) {
      return Err(schema_error("duplicate key `\{key}` in schema JSON object"))
    }
    seen.set(key, true)
    self.skip_ws()
    if self.pos >= self.chars.length() || self.chars[self.pos] != ':' {
      return Err(schema_error("invalid schema JSON: expected `:` after key"))
    }
    self.pos += 1
    match self.check_value() {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
    self.skip_ws()
    if self.pos >= self.chars.length() {
      return Err(schema_error("invalid schema JSON: unterminated object"))
    }
    let sep = self.chars[self.pos]
    self.pos += 1
    if sep == ',' {
      continue
    }
    if sep == '}' {
      self.depth -= 1
      return Ok(())
    }
    return Err(schema_error("invalid schema JSON: expected `,` or `}`"))
  }
  Ok(())
}

///|
fn SchemaJsonScan::check_array(
  self : SchemaJsonScan,
) -> Result[Unit, SchemaError] {
  self.depth += 1
  if self.depth > SCHEMA_JSON_MAX_DEPTH {
    return Err(
      schema_error(
        "schema JSON nesting depth exceeds limit of \{SCHEMA_JSON_MAX_DEPTH}",
      ),
    )
  }
  self.pos += 1
  self.skip_ws()
  if self.pos < self.chars.length() && self.chars[self.pos] == ']' {
    self.pos += 1
    self.depth -= 1
    return Ok(())
  }
  while true {
    match self.check_value() {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
    self.skip_ws()
    if self.pos >= self.chars.length() {
      return Err(schema_error("invalid schema JSON: unterminated array"))
    }
    let sep = self.chars[self.pos]
    self.pos += 1
    if sep == ',' {
      continue
    }
    if sep == ']' {
      self.depth -= 1
      return Ok(())
    }
    return Err(schema_error("invalid schema JSON: expected `,` or `]`"))
  }
  Ok(())
}

///|
/// Bounded structural pre-scan rejecting duplicate object keys after JSON
/// escape decoding (for example `"tables"` vs `"\u0074ables"`).  This runs
/// before the generic JSON parser, whose map-based object model would
/// otherwise silently keep only the last member.
fn validate_schema_json_members(raw : String) -> Result[Unit, SchemaError] {
  if schema_utf8_byte_len(raw) > SchemaLimits::default().max_total_bytes {
    return Err(
      schema_error(
        "schema JSON exceeds maximum size of \{SchemaLimits::default().max_total_bytes} bytes",
      ),
    )
  }
  let chars : Array[Char] = []
  for ch in raw {
    chars.push(ch)
  }
  let scan : SchemaJsonScan = { chars, pos: 0, depth: 0, }
  scan.skip_ws()
  if scan.pos >= scan.chars.length() || scan.chars[scan.pos] != '{' {
    return Err(schema_error("schema JSON root must be an object"))
  }
  match scan.check_value() {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  scan.skip_ws()
  if scan.pos != scan.chars.length() {
    return Err(schema_error("invalid schema JSON: trailing characters"))
  }
  Ok(())
}

///|
/// Unambiguous structural key for a table path. Length prefixes prevent
/// collisions such as `["shop", "orders"]` vs `["shop.orders"]`.
fn schema_path_key(path : Array[String]) -> String {
  let sb = StringBuilder()
  for seg in path {
    sb.write_string(seg.length().to_string())
    sb.write_char(':')
    sb.write_string(seg)
    sb.write_char(';')
  }
  sb.to_string()
}

///|
fn schema_utf8_byte_len(s : String) -> Int32 {
  let mut n = 0
  for ch in s {
    let code = ch.to_int()
    if code <= 0x7F {
      n += 1
    } else if code <= 0x7FF {
      n += 2
    } else if code <= 0xFFFF {
      n += 3
    } else {
      n += 4
    }
  }
  n
}

///|
fn schema_has_control_char(s : String) -> Bool {
  for ch in s {
    let code = ch.to_int()
    if code < 0x20 || code == 0x7F {
      return true
    }
  }
  false
}

///|
fn format_schema_path(path : Array[String]) -> String {
  let sb = StringBuilder()
  sb.write_char('[')
  for i in 0..<path.length() {
    if i > 0 {
      sb.write_string(", ")
    }
    sb.write_char('"')
    sb.write_string(path[i])
    sb.write_char('"')
  }
  sb.write_char(']')
  sb.to_string()
}

///|
/// Validate this catalog against the default schema limits.
pub fn SchemaCatalog::validate(
  self : SchemaCatalog,
) -> Result[Unit, SchemaError] {
  self.validate_with_limits(SchemaLimits::default())
}

///|
/// Validate this catalog against explicit resource limits and structural rules:
/// non-empty paths/segments/columns, non-zero-length identifiers (whitespace
/// is a legal distinct identifier and is never trimmed), no ASCII control
/// characters, no duplicate table paths or duplicate column names, and bounded
/// table/column/identifier/size budgets.
pub fn SchemaCatalog::validate_with_limits(
  self : SchemaCatalog,
  limits : SchemaLimits,
) -> Result[Unit, SchemaError] {
  if self.tables.length() > limits.max_tables {
    return Err(
      schema_error(
        "schema catalog contains too many tables (limit \{limits.max_tables})",
      ),
    )
  }
  let seen_paths : Map[String, Bool] = Map([])
  let mut total_columns = 0
  let mut total_bytes = 0
  for table in self.tables {
    let path = table.path
    if path.is_empty() {
      return Err(schema_error("schema table path must not be empty"))
    }
    for i, seg in path {
      if seg.length() == 0 {
        return Err(
          schema_error(
            "schema table path segment at index \{i} must not be empty",
          ),
        )
      }
      if schema_has_control_char(seg) {
        return Err(
          schema_error(
            "schema table path segment at index \{i} contains an illegal control character",
          ),
        )
      }
      let seg_bytes = schema_utf8_byte_len(seg)
      if seg_bytes > limits.max_identifier_bytes {
        return Err(
          schema_error(
            "schema path segment exceeds identifier byte limit of \{limits.max_identifier_bytes}",
          ),
        )
      }
      total_bytes += seg_bytes
      if total_bytes > limits.max_total_bytes {
        return Err(
          schema_error(
            "schema catalog exceeds total size limit of \{limits.max_total_bytes} bytes",
          ),
        )
      }
    }
    let path_key = schema_path_key(path)
    if seen_paths.contains(path_key) {
      return Err(
        schema_error("duplicate schema table path \{format_schema_path(path)}"),
      )
    }
    seen_paths.set(path_key, true)
    if table.columns.is_empty() {
      return Err(
        schema_error(
          "schema table \{format_schema_path(path)} must declare at least one column",
        ),
      )
    }
    if table.columns.length() > limits.max_columns_per_table {
      return Err(
        schema_error(
          "schema table \{format_schema_path(path)} declares too many columns (limit \{limits.max_columns_per_table})",
        ),
      )
    }
    total_columns += table.columns.length()
    if total_columns > limits.max_total_columns {
      return Err(
        schema_error(
          "schema catalog declares too many total columns (limit \{limits.max_total_columns})",
        ),
      )
    }
    let seen_cols : Map[String, Bool] = Map([])
    for i, col in table.columns {
      if col.length() == 0 {
        return Err(
          schema_error(
            "schema column name at index \{i} of table \{format_schema_path(path)} must not be empty",
          ),
        )
      }
      if schema_has_control_char(col) {
        return Err(
          schema_error(
            "schema column name at index \{i} of table \{format_schema_path(path)} contains an illegal control character",
          ),
        )
      }
      let col_bytes = schema_utf8_byte_len(col)
      if col_bytes > limits.max_identifier_bytes {
        return Err(
          schema_error(
            "schema column name exceeds identifier byte limit of \{limits.max_identifier_bytes}",
          ),
        )
      }
      total_bytes += col_bytes
      if total_bytes > limits.max_total_bytes {
        return Err(
          schema_error(
            "schema catalog exceeds total size limit of \{limits.max_total_bytes} bytes",
          ),
        )
      }
      if seen_cols.contains(col) {
        return Err(
          schema_error(
            "duplicate schema column name `\{col}` in table \{format_schema_path(path)}",
          ),
        )
      }
      seen_cols.set(col, true)
    }
  }
  Ok(())
}

///|
/// Build the validated `path_key -> ordered columns` index used by the resolver.
/// Returns an empty map for an empty catalog so schema-free behavior is exact.
fn schema_columns_map(
  catalog : SchemaCatalog,
) -> Result[Map[String, Array[String]], SchemaError] {
  match catalog.validate() {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let map : Map[String, Array[String]] = Map([])
  for table in catalog.tables {
    map.set(schema_path_key(table.path), table.columns.copy())
  }
  Ok(map)
}

///|
/// Parse and validate a `--schema-json` document.
///
/// Accepted shape:
/// `{"tables":[{"path":["shop","orders"],"columns":["id","amount"]}]}`
fn parse_schema_catalog_json(
  raw : String,
) -> Result[SchemaCatalog, SchemaError] {
  match validate_schema_json_members(raw) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let parsed : Json = @json.parse(raw[:], preserve_number_repr=true) catch {
    err => return Err(schema_error("invalid schema JSON: \{err}"))
  }
  let root = match parsed {
    Json::Object(obj) => obj
    _ => return Err(schema_error("schema JSON root must be an object"))
  }
  for k, _ in root {
    if k != "tables" {
      return Err(
        schema_error(
          "unknown key `\{k}` in schema JSON object; expected only `tables`",
        ),
      )
    }
  }
  let tables_json = match root.get("tables") {
    Some(v) => v
    None => return Err(schema_error("schema JSON object must contain `tables`"))
  }
  let items = match tables_json {
    Json::Array(arr) => arr
    _ => return Err(schema_error("`tables` in schema JSON must be an array"))
  }
  let tables : Array[TableSchema] = []
  for i, item in items {
    let obj = match item {
      Json::Object(o) => o
      _ => return Err(schema_error("schema table entry \{i} must be an object"))
    }
    for k, _ in obj {
      if k != "path" && k != "columns" {
        return Err(
          schema_error(
            "unknown key `\{k}` in schema table entry \{i}; expected only `path` and `columns`",
          ),
        )
      }
    }
    let path_val = match obj.get("path") {
      Some(v) => v
      None =>
        return Err(schema_error("schema table entry \{i} is missing `path`"))
    }
    let columns_val = match obj.get("columns") {
      Some(v) => v
      None =>
        return Err(schema_error("schema table entry \{i} is missing `columns`"))
    }
    let path_segs = match path_val {
      Json::Array(arr) => arr
      _ =>
        return Err(
          schema_error(
            "`path` of schema table entry \{i} must be an array of strings",
          ),
        )
    }
    let path : Array[String] = []
    for j, seg in path_segs {
      match seg {
        Json::String(s) => path.push(s)
        _ =>
          return Err(
            schema_error(
              "`path` entry at index \{j} of schema table entry \{i} must be a string",
            ),
          )
      }
    }
    let col_vals = match columns_val {
      Json::Array(arr) => arr
      _ =>
        return Err(
          schema_error(
            "`columns` of schema table entry \{i} must be an array of strings",
          ),
        )
    }
    let columns : Array[String] = []
    for j, col in col_vals {
      match col {
        Json::String(s) => columns.push(s)
        _ =>
          return Err(
            schema_error(
              "`columns` entry of schema table entry \{i} must be a string (index \{j})",
            ),
          )
      }
    }
    tables.push({ path, columns, })
  }
  let catalog : SchemaCatalog = { tables, }
  match catalog.validate() {
    Ok(_) => Ok(catalog)
    Err(e) => Err(e)
  }
}

///|
/// Public JSON entry point for constructing a validated schema catalog.
pub fn SchemaCatalog::from_json(
  raw : String,
) -> Result[SchemaCatalog, SchemaError] {
  parse_schema_catalog_json(raw)
}

///|
/// Validate an externally constructed catalog and build the resolver index.
fn validated_schema_index(
  catalog : SchemaCatalog,
) -> Result[Map[String, Array[String]], SchemaError] {
  schema_columns_map(catalog)
}
