///|
/// Safety and resource guardrails applied across lexing, parsing, semantic
/// resolution, CTE materialization, and SQL code generation.
#derive(Eq, Debug)
pub(all) struct CompileLimits {
  parse : @syntax.ParseLimits
  max_call_depth : Int32
  max_expansion_steps : Int32
  max_cte_count : Int32
  max_output_bytes : Int32
}

///|
/// Return the default compilation limits balancing rich analytics queries with
/// deterministic protection against recursive macro bombs and OOM inputs.
pub fn CompileLimits::default() -> CompileLimits {
  {
    parse: @syntax.ParseLimits::default(),
    max_call_depth: 32,
    max_expansion_steps: 4096,
    max_cte_count: 128,
    max_output_bytes: 4_194_304,
  }
}
