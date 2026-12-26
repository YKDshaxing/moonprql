///|
/// Process exit code for successful execution.
pub const EXIT_OK : Int32 = 0

///|
/// Process exit code for runtime, compilation, formatting-check, or I/O failures.
pub const EXIT_ERROR : Int32 = 1

///|
/// Process exit code for CLI usage, flag, or argument validation failures.
pub const EXIT_USAGE : Int32 = 2

///|
/// Canonical maximum input byte limit (raw UTF-8 bytes including any leading BOM),
/// shared as the single source of truth between pure `cli/` and native `cmd/moonprql/`.
pub fn default_max_source_bytes() -> Int32 {
  @syntax.ParseLimits::default().max_source_bytes
}

///|
/// Structured I/O error surfaced by `CliIo` callbacks.
#derive(Eq, Debug)
pub(all) enum IoError {
  NotFound(String)
  PermissionDenied(String)
  TooLarge(Int32)
  InvalidUtf8(String)
  Conflict(String)
  IoFailure(String)
}

///|
/// Machine-readable snake_case error code for an `IoError`.
pub fn IoError::code_str(self : IoError) -> String {
  match self {
    NotFound(_) => "io_not_found"
    PermissionDenied(_) => "io_permission_denied"
    TooLarge(_) => "input_too_large"
    InvalidUtf8(_) => "invalid_utf8"
    Conflict(_) => "io_conflict"
    IoFailure(_) => "io_failure"
  }
}

///|
/// Human-readable error message for an `IoError`.
pub fn IoError::message(self : IoError) -> String {
  match self {
    NotFound(msg) => msg
    PermissionDenied(msg) => msg
    TooLarge(limit) =>
      "input exceeds maximum size limit of \{limit} bytes (raw UTF-8 bytes including any BOM)"
    InvalidUtf8(msg) => msg
    Conflict(msg) => msg
    IoFailure(msg) => msg
  }
}

///|
/// Decoded file contents paired with an optional opaque host identity/version
/// token captured at read time so `fmt --write` can reject concurrent edits
/// or symlink swaps before replacing the destination file.
#derive(Eq, Debug)
pub(all) struct FileSnapshot {
  content : String
  version : String?
}

///|
/// Output format for CLI diagnostics written to stderr.
#derive(Eq, Debug)
pub(all) enum ErrorFormat {
  Text
  Json
}

///|
/// Canonical lowercase string name for `ErrorFormat`.
pub fn ErrorFormat::as_str(self : ErrorFormat) -> String {
  match self {
    Text => "text"
    Json => "json"
  }
}

///|
/// Input stream selector distinguishing standard input (`-` before `--` or omitted)
/// from a filesystem path (including a literal `"-"` appearing after `--`).
#derive(Eq, Debug)
pub(all) enum InputSource {
  Stdin
  File(String)
}

///|
/// Human- and machine-readable display label for an `InputSource`.
pub fn InputSource::display_path(self : InputSource) -> String {
  match self {
    Stdin => "<stdin>"
    File(path) => path
  }
}

///|
/// Pure callback interface decoupling 3-target CLI logic from host OS I/O.
///
/// Contracts:
/// - `read_stdin(max_bytes)` and `read_file(path, max_bytes)` read at most `max_bytes`
///   raw UTF-8 bytes (counting any leading BOM), reject larger inputs with `TooLarge`,
///   strictly decode UTF-8 (rejecting invalid sequences with `InvalidUtf8`), and
///   preserve any leading BOM in the returned string.
/// - `write_file(path, content, expected_version)` writes UTF-8 without BOM using safe
///   atomic replacement on regular files so that write, flush, permission, conflict, or
///   replacement failures never truncate or displace the original file. For brand-new
///   files, the native host commits via atomic non-overwriting creation (`linkat` on
///   POSIX; `Flags = 0` / non-replacing rename on Windows) and reports `Conflict` if
///   an entry appears concurrently. For existing files, when `expected_version` is
///   `Some(ver)`, the host performs optimistic concurrency verification against the
///   captured identity/content snapshot before committing (`fmt --write` requires a
///   non-empty version token and refuses unconditional overwrite); note that neither
///   POSIX `renameat(2)` nor non-TxF Win32 exposes a single-syscall compare-and-swap
///   rename predicated on an existing destination's inode/FileId.
/// - `write_stdout(content)` and `write_stderr(content)` check full writes and flushes,
///   returning `Err(IoError)` on write failure or broken pipe.
pub(all) struct CliIo {
  read_stdin : (Int32) -> Result[String, IoError]
  read_file : (String, Int32) -> Result[FileSnapshot, IoError]
  write_file : (String, String, String?) -> Result[Unit, IoError]
  write_stdout : (String) -> Result[Unit, IoError]
  write_stderr : (String) -> Result[Unit, IoError]
}

///|
/// Formatting mode selected for the `fmt` subcommand.
#derive(Eq, Debug)
pub(all) enum FmtMode {
  Stdout
  Check
  Write
}

///|
/// Parsed options for `moonprql compile`.
#derive(Eq, Debug)
pub(all) struct CompileCommand {
  target : @sql.Dialect?
  compact : Bool
  no_signature : Bool
  output : String?
  input : InputSource
}

///|
/// Parsed options for `parse`, `resolve`, and `lineage` subcommands.
#derive(Eq, Debug)
pub(all) struct InspectCommand {
  json : Bool
  input : InputSource
}

///|
/// Parsed options for `moonprql fmt`.
#derive(Eq, Debug)
pub(all) struct FmtCommand {
  mode : FmtMode
  inputs : Array[InputSource]
}

///|
/// Validated CLI subcommand AST produced by `parse_args`.
#derive(Eq, Debug)
pub(all) enum Command {
  Compile(CompileCommand)
  Parse(InspectCommand)
  Resolve(InspectCommand)
  Lineage(InspectCommand)
  Fmt(FmtCommand)
  Targets(Bool)
  Version
  Help(String?)
}

///|
/// Result of validating a complete CLI argument vector (without `argv[0]`).
#derive(Eq, Debug)
pub(all) struct ParsedArgs {
  command : Command
  error_format : ErrorFormat
}

///|
/// Hard maximum source byte limit accepted by the native CLI (`1 MiB`), matching
/// `MP_MAX_VERIFY_BYTES` in `cmd/moonprql/io_bridge.c` so read limits and atomic
/// `fmt --write` verification boundaries stay strictly aligned.
pub const CLI_HARD_MAX_SOURCE_BYTES : Int32 = 1048576

///|
/// Argument parsing or option conflict failure reported prior to any I/O.
#derive(Eq, Debug)
pub(all) struct ArgError {
  message : String
  hint : String?
  error_format : ErrorFormat
}

///|
/// Compiler limits and semantic/SQL policy flags shared across extended CLI commands.
#derive(Eq, Debug)
pub(all) struct CompilerSettings {
  limits : @rq.CompileLimits
  semantic_policy : @semantic.SemanticPolicy
  sql_policy : @sql.SqlPolicy
  open_output_policy : @sql.OpenOutputPolicy
}

///|
/// Construct default `CompilerSettings` matching library defaults.
pub fn CompilerSettings::default() -> CompilerSettings {
  {
    limits: @rq.CompileLimits::default(),
    semantic_policy: @semantic.SemanticPolicy::default(),
    sql_policy: @sql.SqlPolicy::default(),
    open_output_policy: @sql.OpenOutputPolicy::default(),
  }
}

///|
/// Parsed options for the additive `moonprql plan` subcommand.
#derive(Eq, Debug)
pub(all) struct PlanCommand {
  target : @sql.Dialect?
  compact : Bool
  no_signature : Bool
  json : Bool
  input : InputSource
}

///|
/// Parsed options for `moonprql lineage --detailed`.
#derive(Eq, Debug)
pub(all) struct DetailedLineageCommand {
  json : Bool
  detailed : Bool
  input : InputSource
}

///|
/// Additive CLI subcommand AST preserving legacy `pub(all) enum Command` unchanged
/// for source compatibility with existing consumers.
///
/// The public variant set stays identical to the pre-schema interface
/// (`Legacy`, `Plan`, `LineageDetailed`). Schema-aware invocations are carried
/// by `ExtendedParsedArgsWithSchema` instead of new enum members so exhaustive
/// downstream matches remain source-compatible.
#derive(Eq, Debug)
pub(all) enum ExtendedCommand {
  Legacy(Command)
  Plan(PlanCommand)
  LineageDetailed(DetailedLineageCommand)
}

///|
/// Extended result of validating a complete CLI argument vector (without `argv[0]`).
#derive(Eq, Debug)
pub(all) struct ExtendedParsedArgs {
  command : ExtendedCommand
  settings : CompilerSettings
  error_format : ErrorFormat
}

///|
/// Schema-aware parse result: the legacy extended command record plus an
/// optional validated `--schema-json` catalog.
#derive(Eq, Debug)
pub(all) struct ExtendedParsedArgsWithSchema {
  command : ExtendedCommand
  settings : CompilerSettings
  error_format : ErrorFormat
  schema : @semantic.SchemaCatalog?
}
