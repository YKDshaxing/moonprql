///|
/// Root AST node for a parsed PRQL source file.
#derive(Eq, Debug)
pub(all) struct Program {
  stmts : Array[Stmt]
  comments : Array[Comment]
  span : Span
}

///|
/// Annotation attached to a statement, e.g. `@{binding_strength=1}`.
#derive(Eq, Debug)
pub(all) struct Annotation {
  expr : Expr
  span : Span
}

///|
/// Named argument in a call or header directive, e.g. `side:left` or `target:sql.postgres`.
#derive(Eq, Debug)
pub(all) struct NamedArg {
  name : String
  value : Expr
  span : Span
}

///|
/// Declaration syntax used for a variable binding (`let name = ...` vs `... | into name`).
#derive(Eq, Debug)
pub(all) enum VarKind {
  Let
  Into
}

///|
/// Top-level or module-level statement with optional annotations and span.
#derive(Eq, Debug)
pub(all) struct Stmt {
  kind : StmtKind
  annotations : Array[Annotation]
  span : Span
}

///|
/// Structured type expression in a PRQL 0.13 `type` declaration.
#derive(Eq, Debug)
pub(all) struct TypeExpr {
  kind : TypeExprKind
  span : Span
}

///|
/// Variants of PRQL 0.13 type expressions.
#derive(Eq, Debug)
pub(all) enum TypeExprKind {
  Named(Array[String])
  Tuple(Array[TypeTupleField])
  Array(TypeExpr?)
  Func(Array[TypeExpr]?, TypeExpr?)
}

///|
/// Field inside a tuple/record type expression (`{a = int, b = text, ..}`).
#derive(Eq, Debug)
pub(all) enum TypeTupleField {
  Single(String?, TypeExpr)
  Wildcard
}

///|
/// Variants of PRQL statements.
#derive(Eq, Debug)
pub(all) enum StmtKind {
  PrqlHeader(Array[NamedArg])
  VarDef(String, Expr, VarKind)
  ModuleDef(String, Array[Stmt])
  TypeDef(String, TypeExpr)
  Import(String?, Array[String])
  Query(Expr)
}

///|
/// Scalar and temporal literals supported in PRQL 0.13.
#derive(Eq, Debug)
pub(all) enum Literal {
  Null
  Bool(Bool)
  Int(String)
  Float(String)
  String(String)
  RawString(String)
  Date(String)
  Time(String)
  Timestamp(String)
  ValueAndUnit(String, String)
}

///|
/// Segment of a parsed `f"..."` or `s"..."` interpolated string.
#derive(Eq, Debug)
pub(all) enum InterpolateItem {
  Literal(String)
  Expr(Expr, String?)
}

///|
/// Prefix unary operators in PRQL 0.13 (`-`, `+`, `!`, `==`).
#derive(Eq, Debug)
pub(all) enum UnaryOp {
  Neg
  Pos
  Not
  EqSelf
}

///|
pub fn UnaryOp::symbol(self : UnaryOp) -> String {
  match self {
    Neg => "-"
    Pos => "+"
    Not => "!"
    EqSelf => "=="
  }
}

///|
/// Infix binary operators in PRQL 0.13.
#derive(Eq, Debug)
pub(all) enum BinaryOp {
  Or
  And
  Coalesce
  Eq
  Ne
  RegexSearch
  Lt
  Lte
  Gt
  Gte
  In
  Add
  Sub
  Mul
  DivFloat
  DivInt
  Mod
  Pow
}

///|
pub fn BinaryOp::symbol(self : BinaryOp) -> String {
  match self {
    Or => "||"
    And => "&&"
    Coalesce => "??"
    Eq => "=="
    Ne => "!="
    RegexSearch => "~="
    Lt => "<"
    Lte => "<="
    Gt => ">"
    Gte => ">="
    In => "in"
    Add => "+"
    Sub => "-"
    Mul => "*"
    DivFloat => "/"
    DivInt => "//"
    Mod => "%"
    Pow => "**"
  }
}

///|
/// Numeric binding power (higher binds tighter), matching PRQL 0.13 precedence.
pub fn BinaryOp::precedence(self : BinaryOp) -> Int32 {
  match self {
    Or => 1
    And => 2
    Coalesce => 3
    Eq | Ne | RegexSearch | Lt | Lte | Gt | Gte | In => 4
    Add | Sub => 6
    Mul | DivFloat | DivInt | Mod => 7
    Pow => 8
  }
}

///|
/// Parameter declaration in a PRQL function or lambda (`a`, `b:1`, `x <int>`).
#derive(Eq, Debug)
pub(all) struct FuncParam {
  name : String
  ty : String?
  default_value : Expr?
  span : Span
}

///|
/// Branch inside a `case [cond => val, ...]` expression.
#derive(Eq, Debug)
pub(all) struct CaseBranch {
  condition : Expr
  value : Expr
  span : Span
}

///|
/// PRQL expression AST node with exact UTF-8 byte span.
#derive(Eq, Debug)
pub(all) struct Expr {
  kind : ExprKind
  span : Span
}

///|
/// Expression kinds in PRQL 0.13 PL AST.
#derive(Eq, Debug)
pub(all) enum ExprKind {
  Ident(Array[String])
  Literal(Literal)
  FString(Array[InterpolateItem])
  SString(Array[InterpolateItem])
  Param(String)
  Unary(UnaryOp, Expr)
  Binary(BinaryOp, Expr, Expr)
  Range(Expr?, Expr?)
  Tuple(Array[Expr])
  Array(Array[Expr])
  Assign(String, Expr)
  FuncCall(Expr, Array[Expr], Array[NamedArg])
  Func(Array[FuncParam], Array[FuncParam], String?, Expr)
  Pipeline(Array[Expr])
  Case(Array[CaseBranch])
  Paren(Expr)
}
