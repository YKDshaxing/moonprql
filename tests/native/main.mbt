///|
#borrow(temp_dir_bytes, out_counts)
extern "C" fn c_run_io_bridge_tests(
  temp_dir_bytes : Bytes,
  out_counts : FixedArray[Int32],
) -> Int32 = "moonprql_run_io_bridge_tests"

///|
fn main {
  let args = @env.args()
  if args.length() < 2 || args[1].is_empty() {
    println("usage: io_bridge_test <temp_dir>")
    @env.exit(2)
  }
  let dir_bytes = @utf8.encode(args[1][:])
  let counts : FixedArray[Int32] = [0, 0]
  let rc = c_run_io_bridge_tests(dir_bytes, counts)
  println("IO_BRIDGE_SUMMARY passed=\{counts[0]} total=\{counts[1]}")
  if rc != 0 {
    @env.exit(1)
  }
}
