///|
/// Comment flavor preserved for canonical formatting and documentation extraction.
#derive(Eq, Debug)
pub(all) enum CommentKind {
  Line
  Doc
}

///|
/// A single `#` or `#!` comment captured during lexing.
#derive(Eq, Debug)
pub(all) struct Comment {
  kind : CommentKind
  text : String
  span : Span
  line : Int32
  is_inline : Bool
}

///|
/// Segment inside an interpolated `f"..."` or `s"..."` string token.
#derive(Eq, Debug)
pub(all) enum RawInterpolatePart {
  Literal(String)
  Expr(String, Int32, String?)
}

///|
/// All lexical token kinds in PRQL 0.13.
#derive(Eq, Debug)
pub(all) enum TokenKind {
  Ident(String)
  QuotedIdent(String)
  Int(String)
  Float(String)
  StringLit(String)
  RawStringLit(String)
  FStringLit(Array[RawInterpolatePart])
  SStringLit(Array[RawInterpolatePart])
  DateLit(String)
  TimeLit(String)
  TimestampLit(String)
  IntervalLit(String, String)
  Param(String)
  True
  False
  Null
  Let
  Type
  Import
  Newline
  Pipe
  LParen
  RParen
  LBrace
  RBrace
  LBracket
  RBracket
  AnnotateStart
  Comma
  Dot
  Range
  Colon
  Assign
  Arrow
  FatArrow
  Plus
  Minus
  Star
  Slash
  DoubleSlash
  Percent
  Pow
  Bang
  Eq
  Ne
  RegexSearch
  Lt
  Lte
  Gt
  Gte
  And
  Or
  Coalesce
  Eof
}

///|
/// A lexed token carrying exact UTF-8 byte span and whitespace adjacency flags
/// needed to disambiguate unary call arguments like `sort -salary` from `a - b`.
#derive(Eq, Debug)
pub(all) struct Token {
  kind : TokenKind
  span : Span
  line : Int32
  space_before : Bool
  space_after : Bool
}

///|
/// Complete lexer output including comments for lossless formatting.
#derive(Eq, Debug)
pub(all) struct LexResult {
  tokens : Array[Token]
  comments : Array[Comment]
}

///|
pub fn TokenKind::describe(self : TokenKind) -> String {
  match self {
    Ident(s) => "identifier `\{s}`"
    QuotedIdent(s) => "quoted identifier `` `\{s}` ``"
    Int(s) => "integer `\{s}`"
    Float(s) => "float `\{s}`"
    StringLit(_) => "string literal"
    RawStringLit(_) => "raw string literal"
    FStringLit(_) => "f-string literal"
    SStringLit(_) => "s-string literal"
    DateLit(s) => "date `@\{s}`"
    TimeLit(s) => "time `@\{s}`"
    TimestampLit(s) => "timestamp `@\{s}`"
    IntervalLit(v, u) => "interval `\{v}\{u}`"
    Param(s) => "parameter `$\{s}`"
    True => "`true`"
    False => "`false`"
    Null => "`null`"
    Let => "`let`"
    Type => "`type`"
    Import => "`import`"
    Newline => "newline"
    Pipe => "`|`"
    LParen => "`(`"
    RParen => "`)`"
    LBrace => "`{`"
    RBrace => "`}`"
    LBracket => "`[`"
    RBracket => "`]`"
    AnnotateStart => "`@{`"
    Comma => "`,`"
    Dot => "`.`"
    Range => "`..`"
    Colon => "`:`"
    Assign => "`=`"
    Arrow => "`->`"
    FatArrow => "`=>`"
    Plus => "`+`"
    Minus => "`-`"
    Star => "`*`"
    Slash => "`/`"
    DoubleSlash => "`//`"
    Percent => "`%`"
    Pow => "`**`"
    Bang => "`!`"
    Eq => "`==`"
    Ne => "`!=`"
    RegexSearch => "`~=`"
    Lt => "`<`"
    Lte => "`<=`"
    Gt => "`>`"
    Gte => "`>=`"
    And => "`&&`"
    Or => "`||`"
    Coalesce => "`??`"
    Eof => "end of input"
  }
}
