///|
pub type Span = @syntax.Span

///|
pub type Position = @syntax.Position

///|
pub type ParseLimits = @syntax.ParseLimits

///|
pub type SyntaxError = @syntax.SyntaxError

///|
pub type SyntaxErrorCode = @syntax.SyntaxErrorCode

///|
pub type LexResult = @syntax.LexResult

///|
pub type Program = @syntax.Program

///|
/// Return the semantic version of the MoonPRQL package.
pub fn version() -> String {
  "0.1.0"
}

///|
/// Lex PRQL 0.13 source text into tokens and preserved comments.
pub fn lex(source : String) -> Result[LexResult, SyntaxError] {
  @syntax.lex(source)
}

///|
/// Lex PRQL 0.13 source text with explicit resource limits.
pub fn lex_with_limits(
  source : String,
  limits : ParseLimits,
) -> Result[LexResult, SyntaxError] {
  @syntax.lex_with_limits(source, limits)
}

///|
/// Parse PRQL 0.13 source text into a PL AST.
pub fn parse(source : String) -> Result[Program, SyntaxError] {
  @syntax.parse(source)
}

///|
/// Parse PRQL 0.13 source text into a PL AST with explicit resource limits.
pub fn parse_with_limits(
  source : String,
  limits : ParseLimits,
) -> Result[Program, SyntaxError] {
  @syntax.parse_with_limits(source, limits)
}

///|
/// Parse PRQL 0.13 source text and serialize its PL AST into deterministic JSON.
pub fn parse_to_json(source : String) -> Result[String, SyntaxError] {
  match @syntax.parse(source) {
    Ok(program) => Ok(program.to_json())
    Err(e) => Err(e)
  }
}

///|
/// Parse and canonically format PRQL 0.13 source text (idempotent, comment-preserving).
pub fn format(source : String) -> Result[String, SyntaxError] {
  @syntax.format(source)
}

///|
/// Parse and canonically format PRQL 0.13 source text with explicit resource limits.
pub fn format_with_limits(
  source : String,
  limits : ParseLimits,
) -> Result[String, SyntaxError] {
  @syntax.format_with_limits(source, limits)
}
