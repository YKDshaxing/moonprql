///|
const MP_IO_OK : Int32 = 0

///|
const MP_IO_NOT_FOUND : Int32 = 1

///|
const MP_IO_PERMISSION_DENIED : Int32 = 2

///|
const MP_IO_TOO_LARGE : Int32 = 3

///|
const MP_IO_INVALID_UTF8 : Int32 = 4

///|
const MP_IO_CONFLICT : Int32 = 6

///|
const MP_DETAIL_EMPTY_PATH : Int32 = 1

///|
const MP_DETAIL_NUL_IN_PATH : Int32 = 2

///|
const MP_DETAIL_IS_DIRECTORY : Int32 = 3

///|
const MP_DETAIL_BROKEN_PIPE : Int32 = 4

///|
const MP_DETAIL_DANGLING_LINK : Int32 = 5

///|
const MP_DETAIL_SYMLINK_LOOP : Int32 = 6

///|
const MP_DETAIL_WRITE_FAILED : Int32 = 7

///|
const MP_DETAIL_REPLACE_FAILED : Int32 = 8

///|
const MP_DETAIL_OOM : Int32 = 11

///|
const MP_DETAIL_CONCURRENT_MOD : Int32 = 12

///|
const MP_DETAIL_SYMLINK_SWAP : Int32 = 13

///|
const MP_DETAIL_ACL_FAILED : Int32 = 14

///|
const MP_DETAIL_FLUSH_FAILED : Int32 = 15

///|
const MP_DETAIL_METADATA_FAILED : Int32 = 16

///|
extern "C" fn c_init_stdio() -> Int32 = "moonprql_init_stdio"

///|
#borrow(out_status)
extern "C" fn c_get_raw_argv(
  out_status : FixedArray[Int32],
) -> FixedArray[Bytes] = "moonprql_get_raw_argv"

///|
#borrow(out_status)
extern "C" fn c_read_stdin(
  max_bytes : Int32,
  out_status : FixedArray[Int32],
) -> Bytes = "moonprql_read_stdin"

///|
#borrow(path_bytes, out_status)
extern "C" fn c_read_file(
  path_bytes : Bytes,
  max_bytes : Int32,
  out_status : FixedArray[Int32],
) -> FixedArray[Bytes] = "moonprql_read_file"

///|
#borrow(path_bytes, content_bytes, expected_version_bytes, out_status)
extern "C" fn c_write_file(
  path_bytes : Bytes,
  content_bytes : Bytes,
  expected_version_bytes : Bytes,
  out_status : FixedArray[Int32],
) -> Int32 = "moonprql_write_file"

///|
#borrow(content_bytes, out_status)
extern "C" fn c_write_stream(
  stream_id : Int32,
  content_bytes : Bytes,
  out_status : FixedArray[Int32],
) -> Int32 = "moonprql_write_stream"

///|
fn detail_message(detail : Int32, fallback : String) -> String {
  match detail {
    d if d == MP_DETAIL_EMPTY_PATH => "file path is empty"
    d if d == MP_DETAIL_NUL_IN_PATH => "file path contains an embedded NUL byte"
    d if d == MP_DETAIL_IS_DIRECTORY => "path is a directory"
    d if d == MP_DETAIL_BROKEN_PIPE => "broken pipe"
    d if d == MP_DETAIL_DANGLING_LINK =>
      "refusing to replace dangling symlink or unresolved reparse point"
    d if d == MP_DETAIL_SYMLINK_LOOP => "too many levels of symbolic links"
    d if d == MP_DETAIL_WRITE_FAILED => "failed while writing data"
    d if d == MP_DETAIL_REPLACE_FAILED =>
      "failed while replacing destination file"
    d if d == MP_DETAIL_OOM => "out of memory"
    d if d == MP_DETAIL_CONCURRENT_MOD =>
      "destination file changed on disk during write; refusing to overwrite newer content"
    d if d == MP_DETAIL_SYMLINK_SWAP =>
      "destination path changed into a symlink or reparse point during write"
    d if d == MP_DETAIL_ACL_FAILED =>
      "failed to preserve file permissions or access control list"
    d if d == MP_DETAIL_FLUSH_FAILED =>
      "failed to flush temporary file to storage before replacement"
    d if d == MP_DETAIL_METADATA_FAILED =>
      "failed to capture file identity and version metadata"
    _ => fallback
  }
}

///|
fn status_to_io_error(
  status : FixedArray[Int32],
  max_bytes : Int32,
) -> @cli.IoError {
  let code = status[0]
  let detail = status[1]
  if code == MP_IO_NOT_FOUND {
    NotFound(detail_message(detail, "file or directory not found"))
  } else if code == MP_IO_PERMISSION_DENIED {
    PermissionDenied(detail_message(detail, "permission denied"))
  } else if code == MP_IO_TOO_LARGE {
    TooLarge(max_bytes)
  } else if code == MP_IO_INVALID_UTF8 {
    InvalidUtf8(detail_message(detail, "invalid UTF-8 sequence"))
  } else if code == MP_IO_CONFLICT {
    Conflict(detail_message(detail, "file changed concurrently on disk"))
  } else {
    IoFailure(detail_message(detail, "I/O operation failed"))
  }
}

///|
fn bytes_contain_nul(b : Bytes) -> Bool {
  for i in 0..<b.length() {
    if b[i] == b'\x00' {
      return true
    }
  }
  false
}

///|
fn native_write_stream(
  stream_id : Int32,
  content : String,
) -> Result[Unit, @cli.IoError] {
  let status : FixedArray[Int32] = [0, 0]
  let encoded = @utf8.encode(content[:])
  let rc = c_write_stream(stream_id, encoded, status)
  if rc == MP_IO_OK {
    Ok(())
  } else {
    Err(status_to_io_error(status, 0))
  }
}

///|
fn native_read_stdin(max_bytes : Int32) -> Result[String, @cli.IoError] {
  let status : FixedArray[Int32] = [0, 0]
  let raw = c_read_stdin(max_bytes, status)
  if status[0] != MP_IO_OK {
    return Err(status_to_io_error(status, max_bytes))
  }
  try @utf8.decode(raw[:]) catch {
    @utf8.Malformed(_) =>
      Err(@cli.IoError::InvalidUtf8("standard input is not valid UTF-8"))
  } noraise {
    text => Ok(text)
  }
}

///|
fn native_read_file(
  path : String,
  max_bytes : Int32,
) -> Result[@cli.FileSnapshot, @cli.IoError] {
  let status : FixedArray[Int32] = [0, 0]
  let path_bytes = @utf8.encode(path[:])
  let pair = c_read_file(path_bytes, max_bytes, status)
  if status[0] != MP_IO_OK {
    return Err(status_to_io_error(status, max_bytes))
  }
  let raw = pair[0]
  let ver_raw = pair[1]
  let version : String? = if ver_raw.length() > 0 {
    try @utf8.decode(ver_raw[:]) catch {
      _ => None
    } noraise {
      s => Some(s)
    }
  } else {
    None
  }
  try @utf8.decode(raw[:]) catch {
    @utf8.Malformed(_) =>
      Err(@cli.IoError::InvalidUtf8("file is not valid UTF-8"))
  } noraise {
    text => Ok({ content: text, version, })
  }
}

///|
fn native_write_file(
  path : String,
  content : String,
  expected_version : String?,
) -> Result[Unit, @cli.IoError] {
  let status : FixedArray[Int32] = [0, 0]
  let path_bytes = @utf8.encode(path[:])
  let content_bytes = @utf8.encode(content[:])
  let expected_bytes = match expected_version {
    Some(v) => @utf8.encode(v[:])
    None => b""
  }
  let rc = c_write_file(path_bytes, content_bytes, expected_bytes, status)
  if rc == MP_IO_OK {
    Ok(())
  } else {
    Err(status_to_io_error(status, 0))
  }
}

///|
/// Reuse the exact same separated option-value and bare `--` scanning rules as
/// pure `cli/args.mbt` when reporting invalid OS argument encodings prior to dispatch.
fn detect_error_format_raw(raw_argv : FixedArray[Bytes]) -> @cli.ErrorFormat {
  let opt_args : Array[String?] = []
  for i in 1..<raw_argv.length() {
    let raw = raw_argv[i]
    if bytes_contain_nul(raw) {
      opt_args.push(None)
      continue
    }
    try @utf8.decode(raw[:]) catch {
      _ => opt_args.push(None)
    } noraise {
      s => opt_args.push(Some(s))
    }
  }
  @cli.detect_error_format(opt_args)
}

///|
fn report_invalid_cli_arg(message : String, ef : @cli.ErrorFormat) -> Int32 {
  let out = match ef {
    Json =>
      @cli.format_diagnostic_json(
        None,
        "invalid_argument",
        message,
        None,
        Some(
          "CLI arguments and file paths must be valid UTF-8 without NUL bytes",
        ),
      )
    Text => "error[invalid_argument]: \{message}\n"
  }
  match native_write_stream(2, out) {
    Ok(_) => @cli.EXIT_USAGE
    Err(_) => @cli.EXIT_ERROR
  }
}

///|
fn main {
  if c_init_stdio() != MP_IO_OK {
    ignore(
      native_write_stream(
        2, "error[io_failure]: failed to initialize standard I/O streams\n",
      ),
    )
    @env.exit(@cli.EXIT_ERROR)
  }

  let argv_status : FixedArray[Int32] = [0, 0]
  let raw_argv = c_get_raw_argv(argv_status)
  if argv_status[0] != MP_IO_OK {
    let code = report_invalid_cli_arg(
      "command-line arguments contain invalid Unicode encoding",
      detect_error_format_raw(raw_argv),
    )
    @env.exit(code)
  }

  // Strip argv[0] exactly once and strictly decode every remaining argument.
  let args : Array[String] = []
  for i in 1..<raw_argv.length() {
    let raw = raw_argv[i]
    if bytes_contain_nul(raw) {
      let code = report_invalid_cli_arg(
        "command-line argument #\{i} contains an embedded NUL byte",
        detect_error_format_raw(raw_argv),
      )
      @env.exit(code)
    }
    try @utf8.decode(raw[:]) catch {
      @utf8.Malformed(_) => {
        let code = report_invalid_cli_arg(
          "command-line argument #\{i} is not valid UTF-8",
          detect_error_format_raw(raw_argv),
        )
        @env.exit(code)
      }
    } noraise {
      s => args.push(s)
    }
  }

  let io : @cli.CliIo = {
    read_stdin: native_read_stdin,
    read_file: native_read_file,
    write_file: native_write_file,
    write_stdout: fn(s) { native_write_stream(1, s) },
    write_stderr: fn(s) { native_write_stream(2, s) },
  }
  let code = @cli.run(args, io)
  if code != @cli.EXIT_OK {
    @env.exit(code)
  }
}
