// The SQL keyword table was curated by hand using SQLite's public-domain
// keyword documentation (https://sqlite.org/lang_keywords.html) and the
// target databases' public SQL syntax manuals. It contains no code derived
// from third-party restricted licenses or copyrighted third-party data tables.

///|
/// Target SQL dialect supported by the MoonPRQL SQL backend.
#derive(Eq, Debug)
pub(all) enum Dialect {
  Generic
  Sqlite
  Postgres
  Mysql
  Duckdb
  Clickhouse
  Bigquery
  Ansi
  Mssql
  Snowflake
  Redshift
  Glaredb
  Oracle
}

///|
/// Canonical PRQL target name for this SQL dialect (e.g. `"sql.postgres"`).
pub fn Dialect::as_str(self : Dialect) -> String {
  match self {
    Generic => "sql.generic"
    Sqlite => "sql.sqlite"
    Postgres => "sql.postgres"
    Mysql => "sql.mysql"
    Duckdb => "sql.duckdb"
    Clickhouse => "sql.clickhouse"
    Bigquery => "sql.bigquery"
    Ansi => "sql.ansi"
    Mssql => "sql.mssql"
    Snowflake => "sql.snowflake"
    Redshift => "sql.redshift"
    Glaredb => "sql.glaredb"
    Oracle => "sql.oracle"
  }
}

///|
/// Return the list of concrete SQL dialect targets implemented by the SQL backend.
pub fn implemented_dialects() -> Array[String] {
  [
    "sql.generic", "sql.sqlite", "sql.postgres", "sql.mysql", "sql.duckdb", "sql.clickhouse",
    "sql.bigquery", "sql.ansi", "sql.mssql", "sql.snowflake", "sql.redshift", "sql.glaredb",
    "sql.oracle",
  ]
}

///|
/// Parse a PRQL target string into a concrete implemented `Dialect`.
/// Accepts canonical `"sql.<name>"` and shorthand `"<name>"` for all 13 supported dialects.
/// Explicitly rejects `"sql.any"`, `"any"`, empty strings, and unknown targets with `UnsupportedDialect`.
pub fn Dialect::from_target(target : String) -> Result[Dialect, SqlError] {
  match target {
    "sql.generic" | "generic" => Ok(Generic)
    "sql.sqlite" | "sqlite" => Ok(Sqlite)
    "sql.postgres" | "postgres" => Ok(Postgres)
    "sql.mysql" | "mysql" => Ok(Mysql)
    "sql.duckdb" | "duckdb" => Ok(Duckdb)
    "sql.clickhouse" | "clickhouse" => Ok(Clickhouse)
    "sql.bigquery" | "bigquery" => Ok(Bigquery)
    "sql.ansi" | "ansi" => Ok(Ansi)
    "sql.mssql" | "mssql" => Ok(Mssql)
    "sql.snowflake" | "snowflake" => Ok(Snowflake)
    "sql.redshift" | "redshift" => Ok(Redshift)
    "sql.glaredb" | "glaredb" => Ok(Glaredb)
    "sql.oracle" | "oracle" => Ok(Oracle)
    _ =>
      Err(
        SqlError::new(
          UnsupportedDialect,
          "unknown or unsupported SQL target dialect `\{target}`; supported dialects are `sql.generic`, `sql.sqlite`, `sql.postgres`, `sql.mysql`, `sql.duckdb`, `sql.clickhouse`, `sql.bigquery`, `sql.ansi`, `sql.mssql`, `sql.snowflake`, `sql.redshift`, `sql.glaredb`, and `sql.oracle`",
          @syntax.Span::empty(0),
          hint="use one of: sql.generic, sql.sqlite, sql.postgres, sql.mysql, sql.duckdb, sql.clickhouse, sql.bigquery, sql.ansi, sql.mssql, sql.snowflake, sql.redshift, sql.glaredb, sql.oracle",
        ),
      )
  }
}

///|
/// Parse a CLI/UI target override string where `"sql.any"` / `"any"` mean
/// "inherit from the query's `prql target:...` header (falling back to `sql.generic`)",
/// returning `Ok(None)`, while all 13 concrete dialects return `Ok(Some(dialect))`.
pub fn parse_target_option(target : String) -> Result[Dialect?, SqlError] {
  match target {
    "sql.any" | "any" => Ok(None)
    _ =>
      match Dialect::from_target(target) {
        Ok(d) => Ok(Some(d))
        Err(e) =>
          Err({
            ..e,
            hint: Some(
              "use `sql.any` or one of: sql.generic, sql.sqlite, sql.postgres, sql.mysql, sql.duckdb, sql.clickhouse, sql.bigquery, sql.ansi, sql.mssql, sql.snowflake, sql.redshift, sql.glaredb, sql.oracle",
            ),
          })
      }
  }
}

///|
fn always_quote_ident(dialect : Dialect) -> Bool {
  dialect == Snowflake || dialect == Oracle
}

///|
fn supports_qualify(dialect : Dialect) -> Bool {
  dialect == Duckdb || dialect == Bigquery || dialect == Snowflake
}

///|
fn dialect_lacks_bool_expr(dialect : Dialect) -> Bool {
  dialect == Mssql || dialect == Oracle
}

///|
fn requires_window_order(dialect : Dialect, fn_name : String) -> Bool {
  match dialect {
    Bigquery =>
      match fn_name {
        "std.rank"
        | "std.rank_dense"
        | "std.lag"
        | "std.lead"
        | "std.first"
        | "std.last" => true
        _ => false
      }
    Mssql | Snowflake =>
      match fn_name {
        "std.lag" | "std.lead" | "std.first" | "std.last" => true
        _ => false
      }
    Redshift =>
      match fn_name {
        "std.rank"
        | "std.rank_dense"
        | "std.lag"
        | "std.lead"
        | "std.first"
        | "std.last" => true
        _ => false
      }
    Oracle =>
      match fn_name {
        "std.lag" | "std.lead" => true
        _ => false
      }
    _ => false
  }
}

///|
fn unsorted_ranking_placeholder_order(
  dialect : Dialect,
  fn_name : String,
) -> String? {
  match fn_name {
    "std.row_number" | "std.rank" | "std.rank_dense" =>
      match dialect {
        Mssql => Some("(SELECT NULL)")
        Snowflake | Oracle => Some("1")
        _ => None
      }
    _ => None
  }
}

///|
fn supports_ordered_boolean_window(dialect : Dialect) -> Bool {
  dialect != Snowflake
}

///|
fn dialect_supports_recursive_cte(dialect : Dialect) -> Bool {
  dialect != Glaredb
}

///|
fn dialect_supports_recursive_keyword(dialect : Dialect) -> Bool {
  match dialect {
    Mssql | Oracle => false
    _ => true
  }
}

///|
fn requires_recursive_column_list(dialect : Dialect) -> Bool {
  dialect == Oracle || dialect == Snowflake || dialect == Redshift
}

///|
fn recommends_recursive_column_list(dialect : Dialect) -> Bool {
  dialect == Oracle ||
  dialect == Snowflake ||
  dialect == Redshift ||
  dialect == Mssql ||
  dialect == Ansi
}

///|
fn format_table_alias(
  table_sql : String,
  q_alias : String,
  dialect : Dialect,
) -> String {
  match dialect {
    Oracle => table_sql + " " + q_alias
    _ => table_sql + " AS " + q_alias
  }
}

///|
/// Code-generation and safety configuration for compiling RQ IR to SQL.
#derive(Eq, Debug)
pub(all) struct CompileOptions {
  target : Dialect?
  format : Bool
  signature_comment : Bool
  limits : @rq.CompileLimits
}

///|
/// Default SQL compilation options: inherit target from `QueryDef` (falling back
/// to `Dialect::Generic`), pretty-formatted output, no signature comment, and default limits.
pub fn CompileOptions::default() -> CompileOptions {
  {
    target: None,
    format: true,
    signature_comment: false,
    limits: @rq.CompileLimits::default(),
  }
}

///|
/// Convenience constructor for `CompileOptions` pinning an explicit target dialect.
pub fn CompileOptions::for_dialect(dialect : Dialect) -> CompileOptions {
  {
    target: Some(dialect),
    format: true,
    signature_comment: false,
    limits: @rq.CompileLimits::default(),
  }
}

///|
/// Runtime capability profile declared for `sql.sqlite` SQL generation.
///
/// - `Minimal`: targets minimal SQLite builds compiled without `SQLITE_ENABLE_MATH_FUNCTIONS`
///   or custom `REGEXP` extensions (rejects optional math builtins, `REGEXP`, `STDDEV`, and intervals).
/// - `MathExtensions` (default): targets SQLite builds compiled with `SQLITE_ENABLE_MATH_FUNCTIONS`
///   (`FLOOR`/`CEIL`/`POW`/`SQRT`/`LN`/`LOG10`/`EXP`/trig/log/pi); still rejects `REGEXP`, `STDDEV`, and intervals.
/// - `MathAndRegexp`: additionally enables `REGEXP` for hosts registering a custom SQLite `REGEXP` function;
///   still rejects `STDDEV` and SQL `INTERVAL` literals.
#derive(Eq, Debug)
pub(all) enum SqliteProfile {
  Minimal
  MathExtensions
  MathAndRegexp
}

///|
/// Lowering mode for `std.intersect`.
///
/// - `Upstream` (default): matches `prqlc 0.13.14` per dialect (positional equi-`INNER JOIN`
///   on `sql.sqlite`/`sql.duckdb`/`sql.mssql`, exact multiset intersection on the other supported dialects).
/// - `BagAll`: enforces exact SQL bag-intersection (`INTERSECT ALL`, `min(left, right)` with NULL matching)
///   across all supported dialects, including SQLite/DuckDB/MSSQL.
#derive(Eq, Debug)
pub(all) enum IntersectMode {
  Upstream
  BagAll
}

///|
/// Opt-in SQL lowering policy flags preserving PRQL 0.13.14-compatible defaults.
/// Prefer constructing via `{ ..SqlPolicy::default(), ... }` for forward stability.
#derive(Eq, Debug)
pub(all) struct SqlPolicy {
  /// When `true`, reject `:fmt` format specifiers in `f"..."` and `s"..."` with `UnsupportedFeature`
  /// instead of ignoring `:fmt` per `prqlc 0.13.14`.
  reject_format_specifiers : Bool
  /// Runtime capability profile assumed when targeting `sql.sqlite`.
  sqlite_profile : SqliteProfile
  /// Lowering semantics for `std.intersect`.
  intersect_mode : IntersectMode
}

///|
/// Default SQL policy matching PRQL 0.13.14 compatibility defaults.
pub fn SqlPolicy::default() -> SqlPolicy {
  {
    reject_format_specifiers: false,
    sqlite_profile: MathExtensions,
    intersect_mode: Upstream,
  }
}

///|
/// Opt-in safety policy for outputs of open (schema-less) relations.
///
/// Kept separate from `SqlPolicy` so existing `SqlPolicy` record literals stay
/// source-compatible; pass it through the optional `open_output_policy~`
/// parameter on compile entry points or via `--strict-open-outputs`.
#derive(Eq, Debug)
pub(all) struct OpenOutputPolicy {
  /// When `true`, reject final outputs that combine an open wildcard with
  /// explicit output columns whose names cannot be proven disjoint from the
  /// wildcard's hidden fields, or that expose two independent open wildcards.
  strict_open_outputs : Bool
}

///|
/// Default open-output policy: preserve Batch 1D Round 1 compatibility.
pub fn OpenOutputPolicy::default() -> OpenOutputPolicy {
  { strict_open_outputs: false, }
}

///|
/// Compute the UTF-8 byte length of a string (not UTF-16 code units).
fn utf8_byte_len(s : String) -> Int32 {
  let mut total : Int32 = 0
  for ch in s {
    let code = ch.to_int()
    if code <= 0x7F {
      total += 1
    } else if code <= 0x7FF {
      total += 2
    } else if code <= 0xFFFF {
      total += 3
    } else {
      total += 4
    }
  }
  total
}

///|
/// Convert ASCII uppercase characters to lowercase without altering non-ASCII code points.
fn ascii_to_lower(s : String) -> String {
  let sb = StringBuilder()
  for ch in s {
    if ch >= 'A' && ch <= 'Z' {
      sb.write_char((ch.to_int() + 32).unsafe_to_char())
    } else {
      sb.write_char(ch)
    }
  }
  sb.to_string()
}

///|
/// Convert ASCII lowercase characters to uppercase without altering non-ASCII code points.
fn ascii_to_upper(s : String) -> String {
  let sb = StringBuilder()
  for ch in s {
    if ch >= 'a' && ch <= 'z' {
      sb.write_char((ch.to_int() - 32).unsafe_to_char())
    } else {
      sb.write_char(ch)
    }
  }
  sb.to_string()
}

///|
/// Trim leading and trailing ASCII whitespace (`' '`, `'\t'`, `'\n'`, `'\r'`).
fn trim_ascii_ws(s : String) -> String {
  let chars : Array[Char] = []
  for ch in s {
    chars.push(ch)
  }
  let mut lo : Int32 = 0
  let mut hi : Int32 = chars.length()
  while lo < hi && is_ascii_ws(chars[lo]) {
    lo += 1
  }
  while hi > lo && is_ascii_ws(chars[hi - 1]) {
    hi -= 1
  }
  let sb = StringBuilder()
  for i in lo..<hi {
    sb.write_char(chars[i])
  }
  sb.to_string()
}

///|
fn is_ascii_ws(ch : Char) -> Bool {
  ch == ' ' || ch == '\t' || ch == '\n' || ch == '\r'
}

///|
fn is_ascii_lower(ch : Char) -> Bool {
  ch >= 'a' && ch <= 'z'
}

///|
fn is_ascii_digit(ch : Char) -> Bool {
  ch >= '0' && ch <= '9'
}

///|
/// Check whether a lowercase ASCII identifier is an ANSI SQL or SQLite 3 reserved keyword.
fn is_reserved_sql_keyword(lower : String) -> Bool {
  match lower {
    "abort"
    | "action"
    | "add"
    | "after"
    | "all"
    | "alter"
    | "always"
    | "analyze"
    | "and"
    | "any"
    | "array"
    | "as"
    | "asc"
    | "attach"
    | "autoincrement"
    | "before"
    | "begin"
    | "between"
    | "bigint"
    | "binary"
    | "blob"
    | "boolean"
    | "both"
    | "by"
    | "cascade"
    | "case"
    | "cast"
    | "char"
    | "character"
    | "check"
    | "collate"
    | "column"
    | "commit"
    | "conflict"
    | "constraint"
    | "create"
    | "cross"
    | "cube"
    | "current"
    | "current_date"
    | "current_time"
    | "current_timestamp"
    | "current_user"
    | "database"
    | "date"
    | "day"
    | "decimal"
    | "default"
    | "deferrable"
    | "deferred"
    | "delete"
    | "desc"
    | "detach"
    | "distinct"
    | "do"
    | "double"
    | "drop"
    | "each"
    | "else"
    | "end"
    | "escape"
    | "except"
    | "exclude"
    | "exclusive"
    | "exists"
    | "explain"
    | "extract"
    | "fail"
    | "false"
    | "fetch"
    | "filter"
    | "first"
    | "float"
    | "following"
    | "for"
    | "foreign"
    | "from"
    | "full"
    | "generated"
    | "glob"
    | "grant"
    | "group"
    | "grouping"
    | "groups"
    | "having"
    | "hour"
    | "if"
    | "ignore"
    | "immediate"
    | "in"
    | "index"
    | "indexed"
    | "initially"
    | "inner"
    | "insert"
    | "instead"
    | "int"
    | "integer"
    | "intersect"
    | "interval"
    | "into"
    | "is"
    | "isnull"
    | "join"
    | "key"
    | "last"
    | "lateral"
    | "leading"
    | "left"
    | "like"
    | "limit"
    | "localtime"
    | "localtimestamp"
    | "match"
    | "materialized"
    | "merge"
    | "minute"
    | "month"
    | "natural"
    | "next"
    | "no"
    | "not"
    | "nothing"
    | "notnull"
    | "null"
    | "nulls"
    | "numeric"
    | "of"
    | "offset"
    | "on"
    | "only"
    | "or"
    | "order"
    | "others"
    | "outer"
    | "over"
    | "partition"
    | "percent"
    | "plan"
    | "position"
    | "pragma"
    | "preceding"
    | "primary"
    | "qualify"
    | "query"
    | "raise"
    | "range"
    | "real"
    | "recursive"
    | "references"
    | "regexp"
    | "reindex"
    | "release"
    | "rename"
    | "replace"
    | "restrict"
    | "returning"
    | "revoke"
    | "right"
    | "rollback"
    | "rollup"
    | "row"
    | "rows"
    | "savepoint"
    | "second"
    | "select"
    | "session_user"
    | "set"
    | "sets"
    | "smallint"
    | "some"
    | "substring"
    | "table"
    | "temp"
    | "temporary"
    | "then"
    | "ties"
    | "time"
    | "timestamp"
    | "to"
    | "trailing"
    | "transaction"
    | "trigger"
    | "true"
    | "unbounded"
    | "union"
    | "unique"
    | "update"
    | "user"
    | "using"
    | "vacuum"
    | "values"
    | "varchar"
    | "view"
    | "virtual"
    | "when"
    | "where"
    | "window"
    | "with"
    | "within"
    | "without"
    | "year" => true
    _ => false
  }
}

///|
/// Check dialect-specific reserved SQL keywords beyond the shared ANSI/SQLite base table
/// (leaving `Generic` and `Sqlite` bare-identifier behavior 100% unchanged).
fn is_dialect_extra_reserved_keyword(lower : String, dialect : Dialect) -> Bool {
  match dialect {
    Generic | Sqlite | Ansi | Snowflake | Oracle => false
    Postgres | Glaredb =>
      match lower {
        "analyse"
        | "asymmetric"
        | "authorization"
        | "collation"
        | "concurrently"
        | "current_catalog"
        | "current_role"
        | "current_schema"
        | "freeze"
        | "ilike"
        | "overlaps"
        | "placing"
        | "similar"
        | "symmetric"
        | "system_user"
        | "tablesample"
        | "variadic"
        | "verbose" => true
        _ => false
      }
    Mssql =>
      match lower {
        "authorization"
        | "backup"
        | "break"
        | "browse"
        | "bulk"
        | "checkpoint"
        | "close"
        | "clustered"
        | "coalesce"
        | "compute"
        | "contains"
        | "containstable"
        | "continue"
        | "convert"
        | "current_user"
        | "cursor"
        | "database"
        | "dbcc"
        | "deallocate"
        | "declare"
        | "deny"
        | "disk"
        | "distributed"
        | "dump"
        | "errlvl"
        | "exec"
        | "execute"
        | "exit"
        | "external"
        | "file"
        | "fillfactor"
        | "freetext"
        | "freetexttable"
        | "function"
        | "goto"
        | "holdlock"
        | "identity"
        | "identity_insert"
        | "identitycol"
        | "kill"
        | "lineno"
        | "load"
        | "national"
        | "nocheck"
        | "nonclustered"
        | "nullif"
        | "off"
        | "offsets"
        | "open"
        | "opendatasource"
        | "openquery"
        | "openrowset"
        | "openxml"
        | "option"
        | "over"
        | "percent"
        | "pivot"
        | "plan"
        | "precision"
        | "print"
        | "proc"
        | "procedure"
        | "public"
        | "raiserror"
        | "read"
        | "readtext"
        | "reconfigure"
        | "replication"
        | "restore"
        | "return"
        | "revert"
        | "rowcount"
        | "rowguidcol"
        | "rule"
        | "schema"
        | "securityaudit"
        | "semantickeyphrasetable"
        | "semanticsimilaritydetailstable"
        | "semanticsimilaritytable"
        | "setuser"
        | "shutdown"
        | "statistics"
        | "system_user"
        | "tablesample"
        | "textsize"
        | "top"
        | "tran"
        | "truncate"
        | "try_convert"
        | "tsequal"
        | "unpivot"
        | "updatetext"
        | "use"
        | "varying"
        | "waitfor"
        | "while"
        | "writetext" => true
        _ => false
      }
    Redshift =>
      match lower {
        "aes128"
        | "aes256"
        | "allowoverwrite"
        | "analyse"
        | "asymmetric"
        | "authorization"
        | "backup"
        | "blanksasnull"
        | "bytedict"
        | "collation"
        | "compression"
        | "concurrently"
        | "credentials"
        | "current_catalog"
        | "current_role"
        | "current_schema"
        | "current_user_id"
        | "deflate"
        | "delta"
        | "delta32k"
        | "disable"
        | "distkey"
        | "diststyle"
        | "emptyasnull"
        | "enable"
        | "encode"
        | "encrypt"
        | "encryption"
        | "explicit"
        | "freeze"
        | "globaldict256"
        | "globaldict64k"
        | "gzip"
        | "ilike"
        | "interleaved"
        | "like"
        | "lzop"
        | "minus"
        | "mostly13"
        | "mostly32"
        | "mostly8"
        | "new"
        | "offline"
        | "oid"
        | "old"
        | "open"
        | "overlaps"
        | "parallel"
        | "percent"
        | "permissions"
        | "placing"
        | "raw"
        | "readratio"
        | "recover"
        | "rejectlog"
        | "resort"
        | "restore"
        | "similar"
        | "sortkey"
        | "symmetric"
        | "sysdate"
        | "system_user"
        | "tablesample"
        | "tag"
        | "tdes"
        | "text255"
        | "text32k"
        | "timestamp"
        | "top"
        | "truncatecolumns"
        | "variadic"
        | "verbose"
        | "wallet" => true
        _ => false
      }
    Mysql =>
      match lower {
        "accessible"
        | "asensitive"
        | "call"
        | "change"
        | "condition"
        | "continue"
        | "convert"
        | "cume_dist"
        | "cursor"
        | "databases"
        | "day_hour"
        | "day_microsecond"
        | "day_minute"
        | "day_second"
        | "dec"
        | "declare"
        | "delayed"
        | "dense_rank"
        | "describe"
        | "deterministic"
        | "distinctrow"
        | "div"
        | "dual"
        | "elseif"
        | "empty"
        | "enclosed"
        | "escaped"
        | "exit"
        | "first_value"
        | "float4"
        | "float8"
        | "force"
        | "fulltext"
        | "function"
        | "get"
        | "high_priority"
        | "hour_microsecond"
        | "hour_minute"
        | "hour_second"
        | "infile"
        | "inout"
        | "insensitive"
        | "int1"
        | "int2"
        | "int3"
        | "int4"
        | "int8"
        | "io_after_gtids"
        | "io_before_gtids"
        | "iterate"
        | "json_table"
        | "keys"
        | "kill"
        | "lag"
        | "last_value"
        | "lead"
        | "leave"
        | "linear"
        | "lines"
        | "load"
        | "lock"
        | "long"
        | "longblob"
        | "longtext"
        | "loop"
        | "low_priority"
        | "manual"
        | "master_bind"
        | "master_ssl_verify_server_cert"
        | "maxvalue"
        | "mediumblob"
        | "mediumint"
        | "mediumtext"
        | "middleint"
        | "minute_microsecond"
        | "minute_second"
        | "mod"
        | "modifies"
        | "no_write_to_binlog"
        | "nth_value"
        | "ntile"
        | "optimize"
        | "optimizer_costs"
        | "option"
        | "optionally"
        | "out"
        | "outfile"
        | "parallel"
        | "percent_rank"
        | "precision"
        | "procedure"
        | "purge"
        | "rank"
        | "read"
        | "reads"
        | "read_write"
        | "repeat"
        | "require"
        | "resignal"
        | "return"
        | "rlike"
        | "row_number"
        | "schema"
        | "schemas"
        | "second_microsecond"
        | "sensitive"
        | "separator"
        | "show"
        | "signal"
        | "signed"
        | "spatial"
        | "specific"
        | "sql"
        | "sqlexception"
        | "sqlstate"
        | "sqlwarning"
        | "sql_big_result"
        | "sql_calc_found_rows"
        | "sql_small_result"
        | "ssl"
        | "starting"
        | "stored"
        | "straight_join"
        | "system"
        | "tablesample"
        | "terminated"
        | "tinyblob"
        | "tinyint"
        | "tinytext"
        | "undo"
        | "unlock"
        | "unsigned"
        | "usage"
        | "use"
        | "utc_date"
        | "utc_time"
        | "utc_timestamp"
        | "varbinary"
        | "varcharacter"
        | "varying"
        | "while"
        | "write"
        | "xor"
        | "year_month"
        | "zerofill" => true
        _ => false
      }
    Duckdb =>
      match lower {
        "anti"
        | "asof"
        | "asymmetric"
        | "authorization"
        | "collation"
        | "current_catalog"
        | "current_role"
        | "current_schema"
        | "describe"
        | "ilike"
        | "overlaps"
        | "pivot"
        | "positional"
        | "semi"
        | "show"
        | "similar"
        | "summarize"
        | "symmetric"
        | "tablesample"
        | "try_cast"
        | "unpivot"
        | "variadic" => true
        _ => false
      }
    Clickhouse =>
      match lower {
        "anti"
        | "asof"
        | "cluster"
        | "final"
        | "format"
        | "global"
        | "ilike"
        | "interpolate"
        | "outfile"
        | "prewhere"
        | "sample"
        | "semi"
        | "settings"
        | "totals"
        | "tuple" => true
        _ => false
      }
    Bigquery =>
      match lower {
        "assert_rows_modified"
        | "at"
        | "contains"
        | "define"
        | "enum"
        | "hash"
        | "lookup"
        | "new"
        | "proto"
        | "respect"
        | "struct"
        | "tablesample"
        | "treat"
        | "unnest" => true
        _ => false
      }
  }
}

///|
/// Check whether `name` can be emitted unquoted as a bare SQL identifier:
/// strictly `[a-z_][a-z0-9_]*` and not a reserved keyword for `dialect`.
fn is_bare_safe_ident(name : String, dialect : Dialect) -> Bool {
  if name.is_empty() {
    return false
  }
  let mut first = true
  for ch in name {
    if first {
      if !is_ascii_lower(ch) && ch != '_' {
        return false
      }
      first = false
    } else if !is_ascii_lower(ch) && !is_ascii_digit(ch) && ch != '_' {
      return false
    }
  }
  !is_reserved_sql_keyword(name) &&
  !is_dialect_extra_reserved_keyword(name, dialect)
}

///|
/// Safely format a SQL identifier using dialect-exact quoting and escape rules:
/// - `Generic | Sqlite | Postgres | Duckdb`: `"..."` with `"` -> `""`
/// - `Mysql`: `` `...` `` with `` ` `` -> `` `` `` (backslashes are literal in MySQL identifiers)
/// - `Clickhouse | Bigquery`: `` `...` `` with `\` -> `\\`, `` ` `` -> `` \` ``, and `\n`/`\r`/`\t` escaped
/// Rejects empty identifiers and identifiers containing NUL bytes (`\u{0000}`).
fn quote_ident(
  name : String,
  dialect : Dialect,
  span : @syntax.Span,
) -> Result[String, SqlError] {
  if name.is_empty() {
    return Err(
      SqlError::new(InvalidIdentifier, "SQL identifier cannot be empty", span),
    )
  }
  for ch in name {
    if ch == '\u{0000}' {
      return Err(
        SqlError::new(
          InvalidIdentifier,
          "SQL identifier cannot contain NUL byte (\\u0000)",
          span,
        ),
      )
    }
  }
  if !always_quote_ident(dialect) && is_bare_safe_ident(name, dialect) {
    return Ok(name)
  }
  let sb = StringBuilder()
  match dialect {
    Generic
    | Sqlite
    | Postgres
    | Duckdb
    | Ansi
    | Mssql
    | Snowflake
    | Redshift
    | Glaredb
    | Oracle => {
      sb.write_char('"')
      for ch in name {
        if ch == '"' {
          sb.write_string("\"\"")
        } else {
          sb.write_char(ch)
        }
      }
      sb.write_char('"')
    }
    Mysql => {
      sb.write_char('`')
      for ch in name {
        if ch == '`' {
          sb.write_string("``")
        } else {
          sb.write_char(ch)
        }
      }
      sb.write_char('`')
    }
    Clickhouse | Bigquery => {
      sb.write_char('`')
      for ch in name {
        if ch == '\\' {
          sb.write_string("\\\\")
        } else if ch == '`' {
          sb.write_string("\\`")
        } else if ch == '\n' {
          sb.write_string("\\n")
        } else if ch == '\r' {
          sb.write_string("\\r")
        } else if ch == '\t' {
          sb.write_string("\\t")
        } else {
          sb.write_char(ch)
        }
      }
      sb.write_char('`')
    }
  }
  Ok(sb.to_string())
}

///|
/// Safely format a dotted SQL table path (e.g. `["public", "employees"]`) for `dialect`.
fn quote_table_path(
  parts : Array[String],
  dialect : Dialect,
  span : @syntax.Span,
) -> Result[String, SqlError] {
  if parts.is_empty() {
    return Err(
      SqlError::new(InvalidIdentifier, "SQL table path cannot be empty", span),
    )
  }
  let sb = StringBuilder()
  for i in 0..<parts.length() {
    if i > 0 {
      sb.write_char('.')
    }
    match quote_ident(parts[i], dialect, span) {
      Ok(q) => sb.write_string(q)
      Err(e) => return Err(e)
    }
  }
  Ok(sb.to_string())
}

///|
/// Return `true` when `s` contains characters sensitive to backslash/control escape modes
/// (`\`, `\n`, `\r`, `\t`).
fn has_backslash_or_ctrl(s : String) -> Bool {
  for ch in s {
    if ch == '\\' || ch == '\n' || ch == '\r' || ch == '\t' {
      return true
    }
  }
  false
}

///|
fn write_hex_byte(sb : StringBuilder, byte_val : Int32) -> Unit {
  let digits = "0123456789ABCDEF"
  let hi = (byte_val >> 4) & 0x0F
  let lo = byte_val & 0x0F
  sb.write_char(digits[hi].to_int().unsafe_to_char())
  sb.write_char(digits[lo].to_int().unsafe_to_char())
}

///|
/// Encode a string into uppercase UTF-8 hexadecimal bytes (for MySQL `CONVERT(X'...' USING utf8mb4)`).
fn utf8_to_upper_hex(s : String) -> String {
  let sb = StringBuilder()
  for ch in s {
    let code = ch.to_int()
    if code <= 0x7F {
      write_hex_byte(sb, code)
    } else if code <= 0x7FF {
      write_hex_byte(sb, 0xC0 | (code >> 6))
      write_hex_byte(sb, 0x80 | (code & 0x3F))
    } else if code <= 0xFFFF {
      write_hex_byte(sb, 0xE0 | (code >> 12))
      write_hex_byte(sb, 0x80 | ((code >> 6) & 0x3F))
      write_hex_byte(sb, 0x80 | (code & 0x3F))
    } else {
      write_hex_byte(sb, 0xF0 | (code >> 18))
      write_hex_byte(sb, 0x80 | ((code >> 12) & 0x3F))
      write_hex_byte(sb, 0x80 | ((code >> 6) & 0x3F))
      write_hex_byte(sb, 0x80 | (code & 0x3F))
    }
  }
  sb.to_string()
}

///|
/// Escape a NUL-free string as a session-mode-independent SQL string literal for `dialect`:
/// - `Generic | Sqlite | Duckdb`: `'...'` with `'` -> `''` (backslash is always literal)
/// - `Postgres`: `'...'` with `'` -> `''` when free of `\`/ctrl; explicit `E'...'` with `\\`, `''`, `\n`/`\r`/`\t` otherwise (immune to `standard_conforming_strings=off`)
/// - `Mysql`: `'...'` with `'` -> `''` when free of `\`/ctrl; `CONVERT(X'...' USING utf8mb4)` otherwise (immune to `NO_BACKSLASH_ESCAPES`)
/// - `Clickhouse | Bigquery`: `'...'` with `\` -> `\\`, `'` -> `\'`, and `\n`/`\r`/`\t` escaped
fn quote_simple_sql_string_for_dialect(s : String, dialect : Dialect) -> String {
  match dialect {
    Generic | Sqlite | Duckdb | Ansi | Redshift | Glaredb | Oracle => {
      let sb = StringBuilder()
      sb.write_char('\'')
      for ch in s {
        if ch == '\'' {
          sb.write_string("''")
        } else {
          sb.write_char(ch)
        }
      }
      sb.write_char('\'')
      sb.to_string()
    }
    Mssql => {
      let sb = StringBuilder()
      sb.write_string("N'")
      for ch in s {
        if ch == '\'' {
          sb.write_string("''")
        } else {
          sb.write_char(ch)
        }
      }
      sb.write_char('\'')
      sb.to_string()
    }
    Postgres =>
      if !has_backslash_or_ctrl(s) {
        let sb = StringBuilder()
        sb.write_char('\'')
        for ch in s {
          if ch == '\'' {
            sb.write_string("''")
          } else {
            sb.write_char(ch)
          }
        }
        sb.write_char('\'')
        sb.to_string()
      } else {
        let sb = StringBuilder()
        sb.write_string("E'")
        for ch in s {
          if ch == '\\' {
            sb.write_string("\\\\")
          } else if ch == '\'' {
            sb.write_string("''")
          } else if ch == '\n' {
            sb.write_string("\\n")
          } else if ch == '\r' {
            sb.write_string("\\r")
          } else if ch == '\t' {
            sb.write_string("\\t")
          } else {
            sb.write_char(ch)
          }
        }
        sb.write_char('\'')
        sb.to_string()
      }
    Mysql =>
      if !has_backslash_or_ctrl(s) {
        let sb = StringBuilder()
        sb.write_char('\'')
        for ch in s {
          if ch == '\'' {
            sb.write_string("''")
          } else {
            sb.write_char(ch)
          }
        }
        sb.write_char('\'')
        sb.to_string()
      } else {
        "CONVERT(X'" + utf8_to_upper_hex(s) + "' USING utf8mb4)"
      }
    Snowflake => {
      let sb = StringBuilder()
      sb.write_char('\'')
      for ch in s {
        if ch == '\\' {
          sb.write_string("\\\\")
        } else if ch == '\'' {
          sb.write_string("''")
        } else if ch == '\n' {
          sb.write_string("\\n")
        } else if ch == '\r' {
          sb.write_string("\\r")
        } else if ch == '\t' {
          sb.write_string("\\t")
        } else {
          sb.write_char(ch)
        }
      }
      sb.write_char('\'')
      sb.to_string()
    }
    Clickhouse | Bigquery => {
      let sb = StringBuilder()
      sb.write_char('\'')
      for ch in s {
        if ch == '\\' {
          sb.write_string("\\\\")
        } else if ch == '\'' {
          sb.write_string("\\'")
        } else if ch == '\n' {
          sb.write_string("\\n")
        } else if ch == '\r' {
          sb.write_string("\\r")
        } else if ch == '\t' {
          sb.write_string("\\t")
        } else {
          sb.write_char(ch)
        }
      }
      sb.write_char('\'')
      sb.to_string()
    }
  }
}

///|
/// Escape a NUL-free string as a standard SQL single-quoted string literal (`'` -> `''`).
fn quote_simple_sql_string(s : String) -> String {
  quote_simple_sql_string_for_dialect(s, Generic)
}

///|
/// Check whether a string contains a NUL byte (`\u{0000}`).
fn contains_nul(s : String) -> Bool {
  for ch in s {
    if ch == '\u{0000}' {
      return true
    }
  }
  false
}

///|
/// Format a SQL string literal safely for the target dialect.
/// Strings containing NUL (`\u{0000}`) are split into `'...' || CHAR(0) || '...'` in
/// `Dialect::Sqlite` and rejected with `UnsupportedExpression` in all other dialects.
fn quote_string_literal(
  s : String,
  dialect : Dialect,
  span : @syntax.Span,
) -> Result[(String, Bool), SqlError] {
  if !contains_nul(s) {
    if dialect == Redshift && has_backslash_or_ctrl(s) {
      let pieces : Array[String] = []
      let cur = StringBuilder()
      let mut has_cur = false
      for ch in s {
        if ch == '\\' || ch == '\n' || ch == '\r' || ch == '\t' {
          if has_cur {
            pieces.push(quote_simple_sql_string(cur.to_string()))
            cur.reset()
            has_cur = false
          }
          if ch == '\\' {
            pieces.push("CHR(92)")
          } else if ch == '\n' {
            pieces.push("CHR(10)")
          } else if ch == '\r' {
            pieces.push("CHR(13)")
          } else {
            pieces.push("CHR(9)")
          }
        } else {
          cur.write_char(ch)
          has_cur = true
        }
      }
      if has_cur {
        pieces.push(quote_simple_sql_string(cur.to_string()))
      }
      if pieces.length() == 1 {
        return Ok((pieces[0], false))
      }
      let out = StringBuilder()
      for i in 0..<pieces.length() {
        if i > 0 {
          out.write_string(" || ")
        }
        out.write_string(pieces[i])
      }
      return Ok((out.to_string(), true))
    }
    return Ok((quote_simple_sql_string_for_dialect(s, dialect), false))
  }
  match dialect {
    Sqlite => {
      let pieces : Array[String] = []
      let cur = StringBuilder()
      let mut has_cur = false
      for ch in s {
        if ch == '\u{0000}' {
          if has_cur {
            pieces.push(quote_simple_sql_string(cur.to_string()))
            cur.reset()
            has_cur = false
          }
          pieces.push("CHAR(0)")
        } else {
          cur.write_char(ch)
          has_cur = true
        }
      }
      if has_cur {
        pieces.push(quote_simple_sql_string(cur.to_string()))
      }
      if pieces.length() == 1 {
        Ok((pieces[0], false))
      } else {
        let out = StringBuilder()
        for i in 0..<pieces.length() {
          if i > 0 {
            out.write_string(" || ")
          }
          out.write_string(pieces[i])
        }
        Ok((out.to_string(), true))
      }
    }
    _ =>
      Err(
        SqlError::new(
          UnsupportedExpression,
          "string literal containing NUL byte (\\u0000) is not supported in `\{dialect.as_str()}`",
          span,
          hint="use `sql.sqlite` or remove NUL bytes from string literals",
        ),
      )
  }
}

///|
/// Validate and render a PRQL `$param` name for `dialect`:
/// - `Generic | Sqlite | Duckdb`: emits `$name` for `[A-Za-z0-9_]+`.
/// - `Bigquery`: emits `@name` and requires leading ASCII letter or `_` (rejects numeric `@1`).
/// - `Postgres`: accepts 1-based positional decimal parameters `$1`, `$2`, ...; rejects named `$foo` and `$0`.
/// - `Mysql`: rejects `$param` (`UnsupportedFeature`; MySQL only supports anonymous `?` and parses `$name` as identifier).
/// - `Clickhouse`: rejects `$param` (`UnsupportedFeature`; ClickHouse requires typed `{name:Type}` parameters).
fn validate_param_name(
  name : String,
  dialect : Dialect,
  span : @syntax.Span,
) -> Result[String, SqlError] {
  if name.is_empty() {
    return Err(
      SqlError::new(InvalidIdentifier, "parameter name cannot be empty", span),
    )
  }
  let mut first_is_digit = false
  let mut first_is_zero = false
  let mut all_digits = true
  let mut first = true
  for ch in name {
    let is_d = is_ascii_digit(ch)
    let ok = (ch >= 'a' && ch <= 'z') ||
      (ch >= 'A' && ch <= 'Z') ||
      is_d ||
      ch == '_'
    if !ok {
      return Err(
        SqlError::new(
          InvalidIdentifier,
          "invalid SQL parameter name `$\{name}`",
          span,
        ),
      )
    }
    if !is_d {
      all_digits = false
    }
    if first {
      if is_d {
        first_is_digit = true
        if ch == '0' {
          first_is_zero = true
        }
      }
      first = false
    }
  }
  match dialect {
    Generic | Sqlite | Duckdb | Ansi => Ok("$" + name)
    Mssql =>
      if first_is_digit {
        Err(
          SqlError::new(
            UnsupportedFeature,
            "numeric/positional parameter `$\{name}` is not supported in `sql.mssql` (T-SQL `@name` parameters must start with a letter or `_`)",
            span,
            hint="use a named parameter such as `$min_val` (rendered as `@min_val`)",
          ),
        )
      } else {
        Ok("@" + name)
      }
    Oracle =>
      if first_is_digit {
        Err(
          SqlError::new(
            UnsupportedFeature,
            "numeric/positional parameter `$\{name}` is not supported in `sql.oracle` (Oracle `:name` bind variables must start with a letter or `_`)",
            span,
            hint="use a named parameter such as `$min_val` (rendered as `:min_val`)",
          ),
        )
      } else {
        Ok(":" + name)
      }
    Bigquery =>
      if first_is_digit {
        Err(
          SqlError::new(
            UnsupportedFeature,
            "numeric/positional parameter `$\{name}` is not supported in `sql.bigquery` (BigQuery named parameters must start with a letter or `_`)",
            span,
            hint="use a named parameter such as `$min_val` (rendered as `@min_val`)",
          ),
        )
      } else {
        Ok("@" + name)
      }
    Postgres | Redshift => {
      if !all_digits || first_is_zero || name.length() > 5 {
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "parameter `$\{name}` is not supported in `\{dialect.as_str()}` (positional SQL placeholders must be 1-based `$1`..`$65535`)",
            span,
            hint="use positional parameters in range `$1`..`$65535`",
          ),
        )
      }
      let mut num : Int32 = 0
      for ch in name {
        num = num * 10 + (ch.to_int() - '0'.to_int())
      }
      if num < 1 || num > 65535 {
        Err(
          SqlError::new(
            UnsupportedFeature,
            "positional parameter `$\{name}` exceeds maximum of 65535 bind parameters in `\{dialect.as_str()}`",
            span,
            hint="use positional parameters in range `$1`..`$65535`",
          ),
        )
      } else {
        Ok("$" + name)
      }
    }
    Snowflake =>
      Err(
        SqlError::new(
          UnsupportedFeature,
          "parameter `$\{name}` is not supported in `sql.snowflake` (Snowflake SQL API uses positional `?` placeholders and treats `$name` as a session variable)",
          span,
          hint="substitute literal values or bind positional `?` placeholders at the driver level",
        ),
      )
    Glaredb =>
      Err(
        SqlError::new(
          UnsupportedFeature,
          "parameter `$\{name}` is not supported in `sql.glaredb`",
          span,
          hint="substitute literal values directly in the query",
        ),
      )
    Mysql =>
      Err(
        SqlError::new(
          UnsupportedFeature,
          "parameter `$\{name}` is not supported in `sql.mysql` (MySQL prepared statements only accept anonymous `?` placeholders and treat `$name` as an identifier)",
          span,
          hint="substitute literal values or bind `?` placeholders at the driver level",
        ),
      )
    Clickhouse =>
      Err(
        SqlError::new(
          UnsupportedFeature,
          "parameter `$\{name}` is not supported in `sql.clickhouse` (ClickHouse query parameters require explicit `{name:Type}` annotations)",
          span,
          hint="use a typed ClickHouse s-string placeholder such as `s\"{{min_x:Int64}}\"` or substitute literal values",
        ),
      )
  }
}

///|
/// Shared dialect precision/scale validation and mapping for 1-arg and 2-arg
/// `DECIMAL` / `NUMERIC` casts (`DECIMAL(p)` and `DECIMAL(p, s)`).
fn map_decimal_cast(
  raw_ty : String,
  base : String,
  precision : Int32,
  scale : Int32,
  has_scale : Bool,
  dialect : Dialect,
  span : @syntax.Span,
) -> Result[String, SqlError] {
  match dialect {
    Generic | Sqlite | Ansi =>
      if has_scale {
        Ok("\{ascii_to_upper(base)}(\{precision}, \{scale})")
      } else {
        Ok("\{ascii_to_upper(base)}(\{precision})")
      }
    Postgres =>
      if precision > 1000 {
        Err(
          SqlError::new(
            UnsupportedFeature,
            "`\{raw_ty}` precision (\{precision}) exceeds PostgreSQL maximum of 1000",
            span,
          ),
        )
      } else if has_scale {
        Ok("\{ascii_to_upper(base)}(\{precision}, \{scale})")
      } else {
        Ok("\{ascii_to_upper(base)}(\{precision})")
      }
    Mysql =>
      if precision > 65 || scale > 30 {
        Err(
          SqlError::new(
            UnsupportedFeature,
            "`\{raw_ty}` exceeds MySQL DECIMAL limits (max precision 65, max scale 30)",
            span,
          ),
        )
      } else if has_scale {
        Ok("DECIMAL(\{precision}, \{scale})")
      } else {
        Ok("DECIMAL(\{precision})")
      }
    Duckdb | Mssql | Snowflake | Redshift | Glaredb =>
      if precision > 38 {
        Err(
          SqlError::new(
            UnsupportedFeature,
            "`\{raw_ty}` precision (\{precision}) exceeds \{dialect.as_str()} DECIMAL maximum of 38",
            span,
          ),
        )
      } else {
        Ok("DECIMAL(\{precision}, \{scale})")
      }
    Oracle =>
      if precision > 38 {
        Err(
          SqlError::new(
            UnsupportedFeature,
            "`\{raw_ty}` precision (\{precision}) exceeds Oracle NUMBER maximum of 38",
            span,
          ),
        )
      } else if has_scale {
        Ok("NUMBER(\{precision}, \{scale})")
      } else {
        Ok("NUMBER(\{precision})")
      }
    Clickhouse =>
      if precision > 76 {
        Err(
          SqlError::new(
            UnsupportedFeature,
            "`\{raw_ty}` precision (\{precision}) exceeds ClickHouse Decimal maximum of 76",
            span,
          ),
        )
      } else {
        Ok("Decimal(\{precision}, \{scale})")
      }
    Bigquery =>
      Err(
        SqlError::new(
          UnsupportedFeature,
          "parameterized numeric cast `\{raw_ty}` is not allowed inside `CAST` in `sql.bigquery`",
          span,
          hint="cast to unparameterized `numeric` or `decimal` (maps to `NUMERIC`)",
        ),
      )
  }
}

///|
/// Parse a non-negative decimal integer parameter inside a parameterized SQL type
/// (e.g. `64` in `VARCHAR(64)`). Rejects empty, negative, non-digit, or huge values.
fn parse_type_param_uint(raw : String) -> Int32? {
  let trimmed = trim_ascii_ws(raw)
  if trimmed.is_empty() || trimmed.length() > 6 {
    return None
  }
  let mut acc : Int32 = 0
  for ch in trimmed {
    if !is_ascii_digit(ch) {
      return None
    }
    acc = acc * 10 + (ch.to_int() - '0'.to_int())
  }
  Some(acc)
}

///|
/// Validate and map a PRQL `as <type>` cast target into a safe SQL type name.
/// Prevents SQL injection from arbitrary strings in `Cast(expr, ty_name)` by
/// strictly whitelisting primitive PRQL/SQL types and lexically validating
/// parameterized SQL types such as `VARCHAR(64)` and `DECIMAL(10, 2)`.
fn map_cast_type(
  raw_ty : String,
  dialect : Dialect,
  span : @syntax.Span,
) -> Result[String, SqlError] {
  if contains_nul(raw_ty) {
    return Err(
      SqlError::new(
        InvalidIdentifier,
        "cast type name cannot contain NUL byte (\\u0000)",
        span,
      ),
    )
  }
  let trimmed = trim_ascii_ws(raw_ty)
  if trimmed.is_empty() {
    return Err(
      SqlError::new(InvalidIdentifier, "cast type name cannot be empty", span),
    )
  }
  let lower = ascii_to_lower(trimmed)
  // 1. Whitelisted primitive & multi-word SQL types mapped per target dialect
  let simple_mapped : String? = match lower {
    "int" | "int32" =>
      Some(
        match dialect {
          Generic | Mssql => "INT"
          Sqlite | Postgres | Duckdb | Ansi | Snowflake | Redshift | Glaredb =>
            "INTEGER"
          Mysql => "SIGNED"
          Clickhouse => "Int32"
          Bigquery => "INT64"
          Oracle => "NUMBER(10)"
        },
      )
    "integer" =>
      Some(
        match dialect {
          Generic
          | Sqlite
          | Postgres
          | Duckdb
          | Ansi
          | Snowflake
          | Redshift
          | Glaredb => "INTEGER"
          Mssql => "INT"
          Mysql => "SIGNED"
          Clickhouse => "Int32"
          Bigquery => "INT64"
          Oracle => "NUMBER(10)"
        },
      )
    "int64" | "bigint" =>
      Some(
        match dialect {
          Generic
          | Postgres
          | Duckdb
          | Ansi
          | Mssql
          | Snowflake
          | Redshift
          | Glaredb => "BIGINT"
          Sqlite => "INTEGER"
          Mysql => "SIGNED"
          Clickhouse => "Int64"
          Bigquery => "INT64"
          Oracle => "NUMBER(19)"
        },
      )
    "int16" | "smallint" =>
      Some(
        match dialect {
          Generic
          | Postgres
          | Duckdb
          | Ansi
          | Mssql
          | Snowflake
          | Redshift
          | Glaredb => "SMALLINT"
          Sqlite => "INTEGER"
          Mysql => "SIGNED"
          Clickhouse => "Int16"
          Bigquery => "INT64"
          Oracle => "NUMBER(5)"
        },
      )
    "int8" | "tinyint" =>
      Some(
        match dialect {
          Generic | Postgres | Ansi | Redshift | Glaredb => "SMALLINT"
          Sqlite => "INTEGER"
          Mysql => "SIGNED"
          Duckdb | Mssql | Snowflake => "TINYINT"
          Clickhouse => "Int8"
          Bigquery => "INT64"
          Oracle => "NUMBER(3)"
        },
      )
    "float" | "float32" =>
      Some(
        match dialect {
          Generic | Mysql | Duckdb | Snowflake => "FLOAT"
          Sqlite | Postgres | Ansi | Mssql | Redshift | Glaredb => "REAL"
          Clickhouse => "Float32"
          Bigquery => "FLOAT64"
          Oracle => "BINARY_FLOAT"
        },
      )
    "float64" | "double" | "double precision" =>
      Some(
        match dialect {
          Generic | Postgres | Ansi | Redshift | Glaredb => "DOUBLE PRECISION"
          Sqlite => "REAL"
          Mysql | Duckdb | Snowflake => "DOUBLE"
          Mssql => "FLOAT"
          Clickhouse => "Float64"
          Bigquery => "FLOAT64"
          Oracle => "BINARY_DOUBLE"
        },
      )
    "real" =>
      Some(
        match dialect {
          Generic
          | Sqlite
          | Postgres
          | Duckdb
          | Ansi
          | Mssql
          | Redshift
          | Glaredb => "REAL"
          Mysql | Snowflake => "FLOAT"
          Clickhouse => "Float32"
          Bigquery => "FLOAT64"
          Oracle => "BINARY_FLOAT"
        },
      )
    "text" | "string" =>
      Some(
        match dialect {
          Generic | Sqlite | Postgres => "TEXT"
          Mysql => "CHAR"
          Duckdb | Ansi | Snowflake | Redshift | Glaredb => "VARCHAR"
          Mssql => "NVARCHAR(MAX)"
          Clickhouse => "String"
          Bigquery => "STRING"
          Oracle => "VARCHAR2(4000)"
        },
      )
    "varchar" =>
      Some(
        match dialect {
          Generic | Postgres | Duckdb | Ansi | Snowflake | Redshift | Glaredb =>
            "VARCHAR"
          Sqlite => "TEXT"
          Mysql => "CHAR"
          Mssql => "NVARCHAR(MAX)"
          Clickhouse => "String"
          Bigquery => "STRING"
          Oracle => "VARCHAR2(4000)"
        },
      )
    "char" | "character" =>
      Some(
        match dialect {
          Generic | Postgres | Mysql | Ansi | Snowflake | Redshift | Glaredb =>
            "CHAR"
          Mssql => "NCHAR(1)"
          Sqlite => "TEXT"
          Duckdb => "VARCHAR"
          Clickhouse => "String"
          Bigquery => "STRING"
          Oracle => "CHAR(1)"
        },
      )
    "bool" | "boolean" =>
      Some(
        match dialect {
          Generic | Postgres | Duckdb | Ansi | Snowflake | Redshift | Glaredb =>
            "BOOLEAN"
          Mssql => "BIT"
          Sqlite => "INTEGER"
          Mysql => "SIGNED"
          Clickhouse => "Bool"
          Bigquery => "BOOL"
          Oracle => "NUMBER(1)"
        },
      )
    "numeric" =>
      Some(
        match dialect {
          Generic | Sqlite | Postgres | Bigquery | Ansi | Mssql => "NUMERIC"
          Mysql | Duckdb | Glaredb => "DECIMAL"
          Redshift => "DECIMAL(38, 9)"
          Snowflake | Oracle => "NUMBER"
          Clickhouse => "Decimal(38, 9)"
        },
      )
    "decimal" =>
      Some(
        match dialect {
          Generic | Postgres | Mysql | Duckdb | Ansi | Mssql | Glaredb =>
            "DECIMAL"
          Sqlite | Bigquery => "NUMERIC"
          Redshift => "DECIMAL(38, 9)"
          Snowflake | Oracle => "NUMBER"
          Clickhouse => "Decimal(38, 9)"
        },
      )
    "blob" | "bytes" =>
      Some(
        match dialect {
          Generic | Sqlite | Duckdb | Ansi => "BLOB"
          Postgres | Glaredb => "BYTEA"
          Mysql | Snowflake => "BINARY"
          Mssql => "VARBINARY(MAX)"
          Redshift => "VARBYTE"
          Clickhouse => "String"
          Bigquery => "BYTES"
          Oracle => "RAW(2000)"
        },
      )
    "date" =>
      Some(
        match dialect {
          Generic
          | Postgres
          | Mysql
          | Duckdb
          | Bigquery
          | Ansi
          | Mssql
          | Snowflake
          | Redshift
          | Glaredb
          | Oracle => "DATE"
          Sqlite => "TEXT"
          Clickhouse => "Date"
        },
      )
    "time" =>
      match dialect {
        Oracle =>
          return Err(
            SqlError::new(
              UnsupportedFeature,
              "`time` cast target is not supported in `sql.oracle` (Oracle SQL does not provide a standalone `TIME` data type)",
              span,
              hint="cast to `timestamp` or `text` instead",
            ),
          )
        Generic
        | Postgres
        | Mysql
        | Duckdb
        | Bigquery
        | Ansi
        | Mssql
        | Snowflake
        | Redshift
        | Glaredb => Some("TIME")
        Sqlite => Some("TEXT")
        Clickhouse => Some("String")
      }
    "timestamp" =>
      Some(
        match dialect {
          Generic
          | Postgres
          | Duckdb
          | Bigquery
          | Ansi
          | Redshift
          | Glaredb
          | Oracle => "TIMESTAMP"
          Snowflake => "TIMESTAMP_NTZ"
          Sqlite => "TEXT"
          Mysql => "DATETIME"
          Mssql => "DATETIME2"
          Clickhouse => "DateTime"
        },
      )
    _ => None
  }
  match simple_mapped {
    Some(mapped) => return Ok(mapped)
    None => ()
  }
  // 2. Strictly validated parameterized SQL types: BASE(N) or BASE(P, S)
  let chars : Array[Char] = []
  for ch in lower {
    chars.push(ch)
  }
  let mut lparen : Int32 = -1
  let mut rparen : Int32 = -1
  for i in 0..<chars.length() {
    if chars[i] == '(' {
      if lparen != -1 {
        return Err(
          SqlError::new(
            InvalidIdentifier,
            "invalid SQL cast type `\{raw_ty}`",
            span,
          ),
        )
      }
      lparen = i
    } else if chars[i] == ')' {
      if rparen != -1 {
        return Err(
          SqlError::new(
            InvalidIdentifier,
            "invalid SQL cast type `\{raw_ty}`",
            span,
          ),
        )
      }
      rparen = i
    }
  }
  if lparen <= 0 || rparen != chars.length() - 1 || rparen <= lparen + 1 {
    return Err(
      SqlError::new(
        InvalidIdentifier,
        "invalid or unsupported SQL cast type `\{raw_ty}`",
        span,
        hint="use a standard PRQL/SQL type such as `int`, `float`, `text`, `bool`, `VARCHAR(64)`, or `DECIMAL(10, 2)`",
      ),
    )
  }
  let base_sb = StringBuilder()
  for i in 0..<lparen {
    base_sb.write_char(chars[i])
  }
  let base = trim_ascii_ws(base_sb.to_string())
  let args_sb = StringBuilder()
  for i in (lparen + 1)..<rparen {
    args_sb.write_char(chars[i])
  }
  let args_str = args_sb.to_string()
  let parts : Array[String] = []
  let cur = StringBuilder()
  for ch in args_str {
    if ch == ',' {
      parts.push(cur.to_string())
      cur.reset()
    } else {
      cur.write_char(ch)
    }
  }
  parts.push(cur.to_string())
  match parts {
    [p0] =>
      match parse_type_param_uint(p0) {
        Some(n) => {
          let allowed_1 = match base {
            "varchar"
            | "nvarchar"
            | "char"
            | "nchar"
            | "character"
            | "varbinary"
            | "binary"
            | "bit"
            | "float"
            | "decimal"
            | "numeric" => n >= 1
            "time" | "timestamp" => n >= 0 && n <= 9
            _ => false
          }
          if !allowed_1 {
            return Err(
              SqlError::new(
                InvalidIdentifier,
                "invalid parameterized SQL cast type `\{raw_ty}`",
                span,
              ),
            )
          }
          if base == "decimal" || base == "numeric" {
            return map_decimal_cast(raw_ty, base, n, 0, false, dialect, span)
          }
          match dialect {
            Generic | Sqlite | Ansi => Ok("\{ascii_to_upper(base)}(\{n})")
            Postgres | Redshift | Glaredb =>
              match base {
                "nvarchar" => Ok("VARCHAR(\{n})")
                "nchar" => Ok("CHAR(\{n})")
                "varbinary" | "binary" =>
                  Ok(if dialect == Redshift { "VARBYTE" } else { "BYTEA" })
                "float" if n > 53 =>
                  Err(
                    SqlError::new(
                      UnsupportedFeature,
                      "`\{raw_ty}` float precision must be <= 53 in `\{dialect.as_str()}`",
                      span,
                    ),
                  )
                "time" | "timestamp" if n > 6 =>
                  Err(
                    SqlError::new(
                      UnsupportedFeature,
                      "`\{raw_ty}` fractional seconds precision must be <= 6 in `\{dialect.as_str()}`",
                      span,
                    ),
                  )
                _ => Ok("\{ascii_to_upper(base)}(\{n})")
              }
            Mssql =>
              match base {
                "time" =>
                  if n <= 7 {
                    Ok("TIME(\{n})")
                  } else {
                    Err(
                      SqlError::new(
                        UnsupportedFeature,
                        "`\{raw_ty}` fractional seconds precision must be <= 7 in `sql.mssql`",
                        span,
                      ),
                    )
                  }
                "timestamp" =>
                  if n <= 7 {
                    Ok("DATETIME2(\{n})")
                  } else {
                    Err(
                      SqlError::new(
                        UnsupportedFeature,
                        "`\{raw_ty}` fractional seconds precision must be <= 7 in `sql.mssql`",
                        span,
                      ),
                    )
                  }
                "bit" =>
                  Err(
                    SqlError::new(
                      UnsupportedFeature,
                      "`\{raw_ty}` is not supported in `sql.mssql`",
                      span,
                    ),
                  )
                _ => Ok("\{ascii_to_upper(base)}(\{n})")
              }
            Snowflake =>
              match base {
                "nvarchar" => Ok("VARCHAR(\{n})")
                "nchar" => Ok("CHAR(\{n})")
                "varbinary" => Ok("BINARY(\{n})")
                "timestamp" => Ok("TIMESTAMP_NTZ(\{n})")
                "bit" =>
                  Err(
                    SqlError::new(
                      UnsupportedFeature,
                      "`\{raw_ty}` is not supported in `sql.snowflake`",
                      span,
                    ),
                  )
                _ => Ok("\{ascii_to_upper(base)}(\{n})")
              }
            Oracle =>
              match base {
                "varchar" => Ok("VARCHAR2(\{n})")
                "nvarchar" => Ok("NVARCHAR2(\{n})")
                "char" | "character" => Ok("CHAR(\{n})")
                "nchar" => Ok("NCHAR(\{n})")
                "varbinary" | "binary" => Ok("RAW(\{n})")
                "time" =>
                  Err(
                    SqlError::new(
                      UnsupportedFeature,
                      "`\{raw_ty}` is not supported in `sql.oracle` (Oracle SQL has no standalone `TIME` type)",
                      span,
                    ),
                  )
                "timestamp" => Ok("TIMESTAMP(\{n})")
                "float" => Ok("FLOAT(\{n})")
                "bit" =>
                  Err(
                    SqlError::new(
                      UnsupportedFeature,
                      "`\{raw_ty}` is not supported in `sql.oracle`",
                      span,
                    ),
                  )
                _ => Ok("\{ascii_to_upper(base)}(\{n})")
              }
            Duckdb =>
              match base {
                "nvarchar" | "varchar" | "char" | "nchar" | "character" =>
                  Ok("VARCHAR")
                "varbinary" | "binary" => Ok("BLOB")
                "time" => Ok("TIME")
                "timestamp" => Ok("TIMESTAMP")
                "bit" => Ok("BIT")
                "float" => Ok("FLOAT")
                _ => Ok("\{ascii_to_upper(base)}(\{n})")
              }
            Mysql =>
              match base {
                "varchar" | "nvarchar" | "char" | "nchar" | "character" =>
                  Ok("CHAR(\{n})")
                "varbinary" | "binary" => Ok("BINARY(\{n})")
                "float" => Ok("FLOAT")
                "time" =>
                  if n <= 6 {
                    Ok("TIME(\{n})")
                  } else {
                    Err(
                      SqlError::new(
                        UnsupportedFeature,
                        "`\{raw_ty}` fractional seconds precision must be <= 6 in `sql.mysql`",
                        span,
                      ),
                    )
                  }
                "timestamp" =>
                  if n <= 6 {
                    Ok("DATETIME(\{n})")
                  } else {
                    Err(
                      SqlError::new(
                        UnsupportedFeature,
                        "`\{raw_ty}` fractional seconds precision must be <= 6 in `sql.mysql`",
                        span,
                      ),
                    )
                  }
                "bit" =>
                  Err(
                    SqlError::new(
                      UnsupportedFeature,
                      "`\{raw_ty}` is not a valid `CAST` target type in `sql.mysql`",
                      span,
                    ),
                  )
                _ =>
                  Err(
                    SqlError::new(
                      InvalidIdentifier,
                      "invalid parameterized SQL cast type `\{raw_ty}`",
                      span,
                    ),
                  )
              }
            Clickhouse =>
              match base {
                "varchar" | "nvarchar" | "varbinary" | "binary" | "time" =>
                  Ok("String")
                "char" | "nchar" | "character" => Ok("FixedString(\{n})")
                "float" => Ok("Float64")
                "timestamp" => Ok("DateTime64(\{n})")
                "bit" =>
                  Err(
                    SqlError::new(
                      UnsupportedFeature,
                      "`\{raw_ty}` is not supported in `sql.clickhouse`",
                      span,
                    ),
                  )
                _ => Ok("String")
              }
            Bigquery =>
              match base {
                "varchar" | "nvarchar" | "char" | "nchar" | "character" =>
                  Ok("STRING")
                "varbinary" | "binary" => Ok("BYTES")
                "float" => Ok("FLOAT64")
                "time" => Ok("TIME")
                "timestamp" => Ok("TIMESTAMP")
                "bit" =>
                  Err(
                    SqlError::new(
                      UnsupportedFeature,
                      "`\{raw_ty}` is not supported in `sql.bigquery`",
                      span,
                    ),
                  )
                _ => Ok("STRING")
              }
          }
        }
        None =>
          Err(
            SqlError::new(
              InvalidIdentifier,
              "invalid type parameter in SQL cast type `\{raw_ty}`",
              span,
            ),
          )
      }
    [p0, p1] =>
      match (parse_type_param_uint(p0), parse_type_param_uint(p1)) {
        (Some(precision), Some(scale)) =>
          if (base == "decimal" || base == "numeric") &&
            precision >= 1 &&
            scale >= 0 &&
            scale <= precision {
            map_decimal_cast(
              raw_ty, base, precision, scale, true, dialect, span,
            )
          } else {
            Err(
              SqlError::new(
                InvalidIdentifier,
                "invalid precision/scale in SQL cast type `\{raw_ty}`",
                span,
              ),
            )
          }
        _ =>
          Err(
            SqlError::new(
              InvalidIdentifier,
              "invalid type parameters in SQL cast type `\{raw_ty}`",
              span,
            ),
          )
      }
    _ =>
      Err(
        SqlError::new(
          InvalidIdentifier,
          "invalid parameterized SQL cast type `\{raw_ty}`",
          span,
        ),
      )
  }
}
