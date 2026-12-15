///|
/// Semantic category of a built-in PRQL `std.*` function.
#derive(Eq, Debug)
pub(all) enum BuiltinKind {
  Aggregate
  Window
  Scalar
}

///|
/// Metadata describing a built-in PRQL `std.*` function's category, window-frame
/// eligibility, arity bounds, and relation-placeholder support (`this` / `*`).
#derive(Eq, Debug)
pub(all) struct BuiltinSpec {
  canonical : String
  kind : BuiltinKind
  frameable : Bool
  min_args : Int32
  max_args : Int32?
  accepts_relation_placeholder : Bool
}

///|
fn make_builtin(
  canonical : String,
  kind : BuiltinKind,
  frameable : Bool,
  min_args : Int32,
  max_args : Int32?,
  accepts_relation_placeholder : Bool,
) -> BuiltinSpec {
  {
    canonical,
    kind,
    frameable,
    min_args,
    max_args,
    accepts_relation_placeholder,
  }
}

///|
/// Look up a `std.*` built-in function by its identifier path segments.
/// Supports full `std.*` paths as well as short names (`sum`, `lag`, `in`, ...)
/// and prefix-free submodule paths (`text.lower`, `math.round`, `date.to_text`).
pub fn lookup_builtin(parts : Array[String]) -> BuiltinSpec? {
  let normalized : Array[String] = if parts.length() >= 2 && parts[0] == "std" {
    let rest : Array[String] = []
    for i in 1..<parts.length() {
      rest.push(parts[i])
    }
    rest
  } else {
    parts
  }
  match normalized {
    // Aggregates (`frameable: true`; promoted to window calls inside `derive`)
    ["count"] =>
      Some(make_builtin("std.count", Aggregate, true, 0, Some(1), true))
    ["sum"] => Some(make_builtin("std.sum", Aggregate, true, 1, Some(1), false))
    ["average"] =>
      Some(make_builtin("std.average", Aggregate, true, 1, Some(1), false))
    ["min"] => Some(make_builtin("std.min", Aggregate, true, 1, Some(1), false))
    ["max"] => Some(make_builtin("std.max", Aggregate, true, 1, Some(1), false))
    ["stddev"] =>
      Some(make_builtin("std.stddev", Aggregate, true, 1, Some(1), false))
    ["any"] => Some(make_builtin("std.any", Aggregate, true, 1, Some(1), false))
    ["every"] =>
      Some(make_builtin("std.every", Aggregate, true, 1, Some(1), false))

    // Window functions
    // `lag`/`lead`/`rank`/`rank_dense`/`row_number` force `frame: None` in SQL.
    // `first`/`last` accept explicit window frames (`frameable: true`).
    ["lag"] => Some(make_builtin("std.lag", Window, false, 1, Some(2), false))
    ["lead"] => Some(make_builtin("std.lead", Window, false, 1, Some(2), false))
    ["first"] =>
      Some(make_builtin("std.first", Window, true, 1, Some(1), false))
    ["last"] => Some(make_builtin("std.last", Window, true, 1, Some(1), false))
    ["rank"] => Some(make_builtin("std.rank", Window, false, 0, Some(1), true))
    ["rank_dense"] =>
      Some(make_builtin("std.rank_dense", Window, false, 0, Some(1), true))
    ["row_number"] =>
      Some(make_builtin("std.row_number", Window, false, 0, Some(1), true))

    // Text functions (`std.text.*` / `text.*`)
    ["text", "lower"] =>
      Some(make_builtin("std.text.lower", Scalar, false, 1, Some(1), false))
    ["text", "upper"] =>
      Some(make_builtin("std.text.upper", Scalar, false, 1, Some(1), false))
    ["text", "trim"] =>
      Some(make_builtin("std.text.trim", Scalar, false, 1, Some(1), false))
    ["text", "ltrim"] =>
      Some(make_builtin("std.text.ltrim", Scalar, false, 1, Some(1), false))
    ["text", "rtrim"] =>
      Some(make_builtin("std.text.rtrim", Scalar, false, 1, Some(1), false))
    ["text", "length"] =>
      Some(make_builtin("std.text.length", Scalar, false, 1, Some(1), false))
    ["text", "extract"] =>
      Some(make_builtin("std.text.extract", Scalar, false, 3, Some(3), false))
    ["text", "replace"] =>
      Some(make_builtin("std.text.replace", Scalar, false, 3, Some(3), false))
    ["text", "starts_with"] =>
      Some(
        make_builtin("std.text.starts_with", Scalar, false, 2, Some(2), false),
      )
    ["text", "ends_with"] =>
      Some(make_builtin("std.text.ends_with", Scalar, false, 2, Some(2), false))
    ["text", "contains"] =>
      Some(make_builtin("std.text.contains", Scalar, false, 2, Some(2), false))

    // Math functions (`std.math.*` / `math.*`)
    ["math", "abs"] =>
      Some(make_builtin("std.math.abs", Scalar, false, 1, Some(1), false))
    ["math", "floor"] =>
      Some(make_builtin("std.math.floor", Scalar, false, 1, Some(1), false))
    ["math", "ceil"] =>
      Some(make_builtin("std.math.ceil", Scalar, false, 1, Some(1), false))
    ["math", "round"] =>
      Some(make_builtin("std.math.round", Scalar, false, 1, Some(2), false))
    ["math", "pow"] =>
      Some(make_builtin("std.math.pow", Scalar, false, 2, Some(2), false))
    ["math", "sqrt"] =>
      Some(make_builtin("std.math.sqrt", Scalar, false, 1, Some(1), false))
    ["math", "ln"] =>
      Some(make_builtin("std.math.ln", Scalar, false, 1, Some(1), false))
    ["math", "log10"] =>
      Some(make_builtin("std.math.log10", Scalar, false, 1, Some(1), false))
    ["math", "exp"] =>
      Some(make_builtin("std.math.exp", Scalar, false, 1, Some(1), false))
    ["math", "cos"] =>
      Some(make_builtin("std.math.cos", Scalar, false, 1, Some(1), false))
    ["math", "sin"] =>
      Some(make_builtin("std.math.sin", Scalar, false, 1, Some(1), false))
    ["math", "tan"] =>
      Some(make_builtin("std.math.tan", Scalar, false, 1, Some(1), false))
    ["math", "acos"] =>
      Some(make_builtin("std.math.acos", Scalar, false, 1, Some(1), false))
    ["math", "asin"] =>
      Some(make_builtin("std.math.asin", Scalar, false, 1, Some(1), false))
    ["math", "atan"] =>
      Some(make_builtin("std.math.atan", Scalar, false, 1, Some(1), false))
    ["math", "degrees"] =>
      Some(make_builtin("std.math.degrees", Scalar, false, 1, Some(1), false))
    ["math", "radians"] =>
      Some(make_builtin("std.math.radians", Scalar, false, 1, Some(1), false))
    ["math", "pi"] =>
      Some(make_builtin("std.math.pi", Scalar, false, 0, Some(0), false))
    ["math", "log"] =>
      Some(make_builtin("std.math.log", Scalar, false, 2, Some(2), false))

    // Date and general scalar functions
    ["date", "to_text"] =>
      Some(make_builtin("std.date.to_text", Scalar, false, 2, Some(2), false))
    ["coalesce"] =>
      Some(make_builtin("std.coalesce", Scalar, false, 2, None, false))
    ["in"] => Some(make_builtin("std.in", Scalar, false, 2, Some(2), false))
    ["regex"] =>
      Some(make_builtin("std.regex", Scalar, false, 2, Some(2), false))
    ["concat"] =>
      Some(make_builtin("std.concat", Scalar, false, 1, None, false))
    _ => None
  }
}

///|
/// Check whether an identifier path refers to the PRQL type-cast operator `as` / `std.as`.
fn is_cast_ident(parts : Array[String]) -> Bool {
  match parts {
    ["as"] | ["std", "as"] => true
    _ => false
  }
}

///|
/// Normalize a built-in relational transform name (supporting optional `std.` prefix).
fn lookup_transform_name(parts : Array[String]) -> String? {
  let name = match parts {
    [n] => n
    ["std", n] => n
    _ => return None
  }
  match name {
    "from"
    | "from_text"
    | "read_csv"
    | "read_parquet"
    | "read_json"
    | "filter"
    | "derive"
    | "select"
    | "sort"
    | "take"
    | "group"
    | "aggregate"
    | "window"
    | "join"
    | "append"
    | "remove"
    | "intersect"
    | "loop" => Some(name)
    _ => None
  }
}

///|
/// Check whether an expression is the relation placeholder `this` or `*`
/// (valid in `count this`, `count *`, `row_number this`, `rank this`, `rank_dense this`).
fn is_relation_placeholder(expr : @syntax.Expr) -> Bool {
  match strip_parens(expr).kind {
    Ident(["this"]) | Ident(["*"]) => true
    _ => false
  }
}

///|
/// Recursively unwrap `Paren(...)` wrappers around an expression.
fn strip_parens(expr : @syntax.Expr) -> @syntax.Expr {
  let mut cur = expr
  while true {
    match cur.kind {
      Paren(inner) => cur = inner
      _ => break
    }
  }
  cur
}
