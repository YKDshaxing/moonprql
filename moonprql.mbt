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
pub type CompileLimits = @rq.CompileLimits

///|
pub type Query = @rq.Query

///|
pub type SemanticError = @semantic.SemanticError

///|
pub type SemanticErrorCode = @semantic.SemanticErrorCode

///|
/// Return the semantic version of the MoonPRQL package.
pub fn version() -> String {
  "0.1.0"
}

///|
/// Return the list of supported SQL target dialects.
pub fn supported_targets() -> Array[String] {
  @semantic.supported_targets()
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

///|
/// Parse and semantically resolve PRQL 0.13 source text into database-independent RQ IR.
pub fn resolve(source : String) -> Result[Query, SemanticError] {
  @semantic.resolve(source)
}

///|
/// Parse and semantically resolve PRQL 0.13 source text with explicit resource limits.
pub fn resolve_with_limits(
  source : String,
  limits : CompileLimits,
) -> Result[Query, SemanticError] {
  @semantic.resolve_with_limits(source, limits)
}

///|
/// Semantically resolve a pre-parsed PL AST into database-independent RQ IR.
pub fn resolve_program(
  program : Program,
  limits~ : CompileLimits = @rq.CompileLimits::default(),
) -> Result[Query, SemanticError] {
  @semantic.resolve_program(program, limits~)
}

///|
/// Parse and resolve PRQL 0.13 source text, serializing the RQ IR into deterministic JSON.
pub fn resolve_to_json(source : String) -> Result[String, SemanticError] {
  match @semantic.resolve(source) {
    Ok(query) => Ok(query.to_json())
    Err(e) => Err(e)
  }
}
