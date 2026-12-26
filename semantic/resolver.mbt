///|
/// Lexical scope environment mapping identifiers and submodules to bindings.
priv struct Env {
  bindings : Map[String, Binding]
  modules : Map[String, Env]
  parent : Env?
}

///|
/// Lazy expression thunk capturing call-site lexical environment and active
/// recursion guards (`active_calls`, `active_vars`) to prevent false recursion
/// errors on nested calls such as `add (add 1 2) 3`.
priv struct BoundExpr {
  expr : @syntax.Expr
  env : Env
  active_calls : Array[Int32]
  active_vars : Array[Int32]
}

///|
/// Symbol binding stored inside an `Env`.
priv enum Binding {
  Var(Int32, String, @syntax.Expr, @syntax.VarKind, Env, @syntax.Span)
  Func(
    Int32,
    String,
    Array[@syntax.FuncParam],
    Array[@syntax.FuncParam],
    String?,
    @syntax.Expr,
    Env,
  )
  Param(BoundExpr)
  CurrentRelation
  TypeDef(Int32, String, @syntax.TypeExpr, Env, @syntax.Span)
  Import(Int32, Array[String], Env, @syntax.Span)
}

///|
/// Unified lookup result after following lexical scopes, modules, imports, and `std.*`.
priv enum ResolvedBinding {
  User(Binding)
  StdBuiltin(BuiltinSpec)
  StdTransform(String)
  StdCast
  StdType(ExpectedParamType)
  StdModule(Array[String])
  Module(Env)
}

///|
/// Active evaluation context tracking lexical environment and cycle-detection stacks.
priv struct EvalCtx {
  env : Env
  active_calls : Array[Int32]
  active_vars : Array[Int32]
}

///|
/// Lazy named argument thunk captured during partial application of a built-in transform.
priv struct BoundNamedArg {
  name : String
  expr : @syntax.Expr
  ctx : EvalCtx
  span : @syntax.Span
}

///|
/// Unified internal callable value supporting curried / partially-applied user functions,
/// lambdas, `std.*` builtins, `std.as` casts, and built-in relational transforms.
priv enum Callable {
  /// `(bid, fname, decl_env, bound_env, remaining_pos, remaining_named, return_ty, body)`
  UserClosure(
    Int32,
    String,
    Env,
    Env,
    Array[@syntax.FuncParam],
    Array[@syntax.FuncParam],
    String?,
    @syntax.Expr,
  )
  StdBuiltinPartial(BuiltinSpec, Array[BoundExpr])
  StdCastPartial(Array[BoundExpr])
  StdTransformPartial(String, Array[BoundExpr], Array[BoundNamedArg])
}

///|
/// Tracks the source behind an unknown-schema wildcard `cid` so downstream column
/// materialization preserves exact lineage through tables, set operations, and loops.
priv enum WildcardOrigin {
  Table(Int32, Int32)
  SetOpWildcard(@rq.SetOpKind, Int32, Int32)
  LoopWildcard(Int32, Int32, Int32)
}

///|
/// Active relational pipeline state mutated as transforms are lowered.
priv struct PipelineState {
  transforms : Array[@rq.Transform]
  mut frame : Frame
  /// Current relation scope owned by this pipeline state (copy-on-write value).
  mut scope : RelationScope
  mut in_window : Bool
  mut sort_mutated_in_window : Bool
  mut sql_sort : Array[@rq.ColumnSort]
  mut window_entry_sql_sort : Array[@rq.ColumnSort]
  mut reset_window_sort_anchor : Bool
}

///|
/// Expression lowering context governing column visibility, aggregation rules,
/// window hoisting, and `join` condition disambiguation.
priv enum ExprMode {
  PureScalar
  Row(Bool, Bool)
  Aggregate(Array[Int32])
  InsideAggregate
  Join(JoinSide, JoinSide)
}

///|
/// One side of a JOIN condition resolution context: its visible frame and the
/// owned logical relation scope that decides alias / qualified visibility.
priv struct JoinSide {
  frame : Frame
  scope : RelationScope
}

///|
/// Lowered expression plus optional atomic window metadata when the expression is
/// a single top-level window (or promoted aggregate) call.
priv struct LoweredExpr {
  expr : @rq.Expr
  atomic_window : @rq.Window?
}

///|
/// Opt-in semantic resolution policy flags controlling strictness and extensions
/// while keeping PRQL 0.13.14-compatible defaults.
/// Prefer constructing via `{ ..SemanticPolicy::default(), ... }` for forward stability.
#derive(Eq, Debug)
pub(all) struct SemanticPolicy {
  /// When `true`, reject duplicate output aliases in the same `select`, `derive`, or `aggregate` stage.
  strict_duplicate_aliases : Bool
  /// When `true`, reject calls whose function body has a statically known type incompatible with its declared return type.
  strict_return_types : Bool
  /// When `true`, preserve explicit `ROWS`/`RANGE`/`rolling`/`expanding` frames on `std.first`/`std.last`
  /// instead of omitting them per `prqlc 0.13.14`.
  first_last_explicit_frames : Bool
}

///|
/// Default semantic policy matching PRQL 0.13.14 compatibility defaults.
pub fn SemanticPolicy::default() -> SemanticPolicy {
  {
    strict_duplicate_aliases: false,
    strict_return_types: false,
    first_last_explicit_frames: false,
  }
}

///|
/// Combined semantic resolution limits and opt-in policy flags.
/// Prefer constructing via `{ ..ResolveOptions::default(), ... }` for forward stability.
#derive(Eq, Debug)
pub(all) struct ResolveOptions {
  limits : @rq.CompileLimits
  policy : SemanticPolicy
}

///|
/// Default semantic resolution options (`CompileLimits::default()` + `SemanticPolicy::default()`).
pub fn ResolveOptions::default() -> ResolveOptions {
  { limits: @rq.CompileLimits::default(), policy: SemanticPolicy::default(), }
}

///|
/// Global semantic resolution state producing a single `@rq.Query`.
priv struct Resolver {
  limits : @rq.CompileLimits
  policy : SemanticPolicy
  tables : Array[@rq.TableDecl]
  columns : Array[@rq.ColumnMeta]
  mut next_table_ref_id : Int32
  mut next_binding_id : Int32
  mut call_depth : Int32
  mut eval_depth : Int32
  mut expansion_steps : Int32
  mut cte_count : Int32
  extern_table_cache : Map[String, Int32]
  cached_tables : Map[Int32, Int32]
  table_ref_columns : Map[Int32, Array[(@rq.RelationColumn, Int32)]]
  tref_col_cache : Map[Int32, Map[String, Int32]]
  wildcard_origins : Map[Int32, WildcardOrigin]
  wildcard_col_cache : Map[Int32, Map[String, Int32]]
  mut derive_stage : DeriveStage?
  // Inner projection cid -> original partition key cid for open group outputs.
  open_group_keys : Map[Int32, Int32]
  // Optional closed schema catalog index: structural path key -> ordered columns.
  schema_columns : Map[String, Array[String]]
  // Closed schema-backed table refs: ordered (column name, original cid).
  schema_tref_cols : Map[Int32, Array[(String, Int32)]]
  // Global monotonic private QualifierId allocator only. Qualifier bindings
  // and their lifecycle live in the RelationScope owned by each PipelineState.
  mut next_qualifier_id : Int32
  // Field-level binding provenance/certainty keyed by new binding cid.
  field_bindings : Map[Int32, FieldBinding]
  // Unknown-wildcard cid -> unique origin identity (allocated per instance).
  wildcard_binding_origins : Map[Int32, Int32]
  // Table-ref instance -> wildcard origins visible in that instance.
  tref_wildcard_origins : Map[Int32, Array[Int32]]
  // Immutable relation export contracts keyed by table declaration id.
  relation_exports : Map[Int32, RelationExport]
  mut next_origin_id : Int32
  registered_type_defs : Array[
    (Int32, String, @syntax.TypeExpr, Env, @syntax.Span),
  ]
  resolved_types : Map[Int32, ExpectedParamType]
}

///|
fn Resolver::new_with_schema_map(
  limits : @rq.CompileLimits,
  policy : SemanticPolicy,
  schema_columns : Map[String, Array[String]],
) -> Resolver {
  {
    limits,
    policy,
    tables: [],
    columns: [],
    next_table_ref_id: 0,
    next_binding_id: 0,
    call_depth: 0,
    eval_depth: 0,
    expansion_steps: 0,
    cte_count: 0,
    extern_table_cache: Map([]),
    cached_tables: Map([]),
    table_ref_columns: Map([]),
    tref_col_cache: Map([]),
    wildcard_origins: Map([]),
    wildcard_col_cache: Map([]),
    derive_stage: None,
    open_group_keys: Map([]),
    schema_columns,
    schema_tref_cols: Map([]),
    next_qualifier_id: 0,
    field_bindings: Map([]),
    wildcard_binding_origins: Map([]),
    tref_wildcard_origins: Map([]),
    relation_exports: Map([]),
    next_origin_id: 0,
    registered_type_defs: [],
    resolved_types: Map([]),
  }
}

///|
/// Parse and resolve PRQL source text into a Relational Query IR using default limits.
pub fn resolve(source : String) -> Result[@rq.Query, SemanticError] {
  resolve_with_limits(source, @rq.CompileLimits::default())
}

///|
/// Parse and resolve PRQL source text into a Relational Query IR using explicit limits.
pub fn resolve_with_limits(
  source : String,
  limits : @rq.CompileLimits,
) -> Result[@rq.Query, SemanticError] {
  match @syntax.parse_with_limits(source, limits.parse) {
    Ok(program) => resolve_program(program, limits~)
    Err(err) => Err(SemanticError::from_syntax_error(err))
  }
}

///|
/// Parse and resolve PRQL source text into a Relational Query IR using explicit limits and policy.
pub fn resolve_with_options(
  source : String,
  options : ResolveOptions,
) -> Result[@rq.Query, SemanticError] {
  match @syntax.parse_with_limits(source, options.limits.parse) {
    Ok(program) => resolve_program_with_options(program, options)
    Err(err) => Err(SemanticError::from_syntax_error(err))
  }
}

///|
/// Parse and resolve PRQL source text with an optional closed schema catalog.
pub fn resolve_with_schema(
  source : String,
  schema : SchemaCatalog,
) -> Result[@rq.Query, SemanticError] {
  resolve_with_schema_and_options(source, ResolveOptions::default(), schema)
}

///|
/// Parse and resolve PRQL source text with explicit options and an optional
/// closed schema catalog. An empty catalog behaves identically to omitting it.
pub fn resolve_with_schema_and_options(
  source : String,
  options : ResolveOptions,
  schema : SchemaCatalog,
) -> Result[@rq.Query, SemanticError] {
  let schema_columns = match validated_schema_index(schema) {
    Ok(m) => m
    Err(e) =>
      return Err(
        SemanticError::new(
          InvalidArgument,
          "invalid_schema: \{e.message}",
          @syntax.Span::empty(0),
          hint="schema catalog validation failed",
        ),
      )
  }
  match @syntax.parse_with_limits(source, options.limits.parse) {
    Ok(program) =>
      resolve_program_with_options_and_schema_map(
        program, options, schema_columns,
      )
    Err(err) => Err(SemanticError::from_syntax_error(err))
  }
}

///|
const HARD_MAX_AST_DEPTH : Int32 = 512

///|
const HARD_MAX_TRAVERSAL_STEPS : Int32 = 500_000

///|
priv enum PlDepthWork {
  StmtWork(@syntax.Stmt, Int32)
  ExprWork(@syntax.Expr, Int32)
  TypeWork(@syntax.TypeExpr, Int32)
}

///|
fn charge_pl_step(
  steps_ref : Array[Int32],
  span : @syntax.Span,
) -> Result[Unit, SemanticError] {
  steps_ref[0] += 1
  if steps_ref[0] > HARD_MAX_TRAVERSAL_STEPS {
    return Err(
      SemanticError::new(
        ExpansionStepsExceeded,
        "AST traversal exceeds safety budget of \{HARD_MAX_TRAVERSAL_STEPS} visited nodes",
        span,
      ),
    )
  }
  Ok(())
}

///|
/// Iterative O(N) structural AST height guard (N = expanded visited nodes, bounded
/// by `HARD_MAX_TRAVERSAL_STEPS`, charged on push so wide hand-constructed nodes
/// cannot overshoot the workstack budget) protecting `resolve_program*`.
fn validate_program_ast_depth(
  program : @syntax.Program,
  configured_limit : Int32,
) -> Result[Unit, SemanticError] {
  let max_depth = if configured_limit <= 0 {
    0
  } else if configured_limit > HARD_MAX_AST_DEPTH {
    HARD_MAX_AST_DEPTH
  } else {
    configured_limit
  }
  let stack : Array[PlDepthWork] = []
  let steps_ref : Array[Int32] = [0]
  let push_work = fn(
    item : PlDepthWork,
    span : @syntax.Span,
  ) -> Result[Unit, SemanticError] {
    match charge_pl_step(steps_ref, span) {
      Ok(_) => {
        stack.push(item)
        Ok(())
      }
      Err(e) => Err(e)
    }
  }
  let mut i = program.stmts.length() - 1
  while i >= 0 {
    match push_work(StmtWork(program.stmts[i], 1), program.span) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
    i -= 1
  }
  while !stack.is_empty() {
    match stack.pop() {
      None => break
      Some(StmtWork(stmt, d)) => {
        if d > max_depth {
          return Err(
            SemanticError::new(
              SyntaxError,
              "AST nesting depth exceeds limit of \{max_depth}",
              stmt.span,
            ),
          )
        }
        for ann in stmt.annotations {
          match push_work(ExprWork(ann.expr, d + 1), stmt.span) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
        }
        match stmt.kind {
          PrqlHeader(args) =>
            for na in args {
              match push_work(ExprWork(na.value, d + 1), stmt.span) {
                Ok(_) => ()
                Err(e) => return Err(e)
              }
            }
          VarDef(_, expr, _) | Query(expr) =>
            match push_work(ExprWork(expr, d + 1), stmt.span) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
          ModuleDef(_, body) => {
            let mut j = body.length() - 1
            while j >= 0 {
              match push_work(StmtWork(body[j], d + 1), stmt.span) {
                Ok(_) => ()
                Err(e) => return Err(e)
              }
              j -= 1
            }
          }
          TypeDef(_, ty) =>
            match push_work(TypeWork(ty, d + 1), stmt.span) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
          Import(_, _) => ()
        }
      }
      Some(TypeWork(ty, d)) => {
        if d > max_depth {
          return Err(
            SemanticError::new(
              SyntaxError,
              "AST nesting depth exceeds limit of \{max_depth}",
              ty.span,
            ),
          )
        }
        match ty.kind {
          Named(_) => ()
          Tuple(fields) =>
            for f in fields {
              match f {
                Single(_, fty) =>
                  match push_work(TypeWork(fty, d + 1), ty.span) {
                    Ok(_) => ()
                    Err(e) => return Err(e)
                  }
                Wildcard => ()
              }
            }
          Array(Some(elem)) =>
            match push_work(TypeWork(elem, d + 1), ty.span) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
          Array(None) => ()
          Func(params_opt, ret_opt) => {
            match params_opt {
              Some(ps) =>
                for p in ps {
                  match push_work(TypeWork(p, d + 1), ty.span) {
                    Ok(_) => ()
                    Err(e) => return Err(e)
                  }
                }
              None => ()
            }
            match ret_opt {
              Some(r) =>
                match push_work(TypeWork(r, d + 1), ty.span) {
                  Ok(_) => ()
                  Err(e) => return Err(e)
                }
              None => ()
            }
          }
        }
      }
      Some(ExprWork(expr, d)) => {
        if d > max_depth {
          return Err(
            SemanticError::new(
              SyntaxError,
              "AST nesting depth exceeds limit of \{max_depth}",
              expr.span,
            ),
          )
        }
        match expr.kind {
          Ident(_) | Literal(_) | Param(_) => ()
          FString(items) | SString(items) =>
            for item in items {
              match item {
                Literal(_) => ()
                Expr(inner, _) =>
                  match push_work(ExprWork(inner, d + 1), expr.span) {
                    Ok(_) => ()
                    Err(e) => return Err(e)
                  }
              }
            }
          Unary(_, inner) | Assign(_, inner) | Paren(inner) =>
            match push_work(ExprWork(inner, d + 1), expr.span) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
          Binary(_, lhs, rhs) => {
            match push_work(ExprWork(rhs, d + 1), expr.span) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
            match push_work(ExprWork(lhs, d + 1), expr.span) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
          }
          Range(start_opt, end_opt) => {
            match end_opt {
              Some(e) =>
                match push_work(ExprWork(e, d + 1), expr.span) {
                  Ok(_) => ()
                  Err(err) => return Err(err)
                }
              None => ()
            }
            match start_opt {
              Some(s) =>
                match push_work(ExprWork(s, d + 1), expr.span) {
                  Ok(_) => ()
                  Err(err) => return Err(err)
                }
              None => ()
            }
          }
          Tuple(items) | Array(items) | Pipeline(items) => {
            let mut j = items.length() - 1
            while j >= 0 {
              match push_work(ExprWork(items[j], d + 1), expr.span) {
                Ok(_) => ()
                Err(e) => return Err(e)
              }
              j -= 1
            }
          }
          FuncCall(callee, args, named_args) => {
            for na in named_args {
              match push_work(ExprWork(na.value, d + 1), expr.span) {
                Ok(_) => ()
                Err(e) => return Err(e)
              }
            }
            let mut j = args.length() - 1
            while j >= 0 {
              match push_work(ExprWork(args[j], d + 1), expr.span) {
                Ok(_) => ()
                Err(e) => return Err(e)
              }
              j -= 1
            }
            match push_work(ExprWork(callee, d + 1), expr.span) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
          }
          Func(pos_params, named_params, _, body) => {
            match push_work(ExprWork(body, d + 1), expr.span) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
            for p in named_params {
              match p.default_value {
                Some(dv) =>
                  match push_work(ExprWork(dv, d + 1), expr.span) {
                    Ok(_) => ()
                    Err(e) => return Err(e)
                  }
                None => ()
              }
            }
            for p in pos_params {
              match p.default_value {
                Some(dv) =>
                  match push_work(ExprWork(dv, d + 1), expr.span) {
                    Ok(_) => ()
                    Err(e) => return Err(e)
                  }
                None => ()
              }
            }
          }
          Case(branches) =>
            for br in branches {
              match push_work(ExprWork(br.value, d + 1), expr.span) {
                Ok(_) => ()
                Err(e) => return Err(e)
              }
              match push_work(ExprWork(br.condition, d + 1), expr.span) {
                Ok(_) => ()
                Err(e) => return Err(e)
              }
            }
        }
      }
    }
  }
  Ok(())
}

///|
fn charge_produced_rq_step(
  steps_ref : Array[Int32],
  span : @syntax.Span,
) -> Result[Unit, SemanticError] {
  steps_ref[0] += 1
  if steps_ref[0] > HARD_MAX_TRAVERSAL_STEPS {
    return Err(
      SemanticError::new(
        ExpansionStepsExceeded,
        "generated RQ traversal exceeds safety budget of \{HARD_MAX_TRAVERSAL_STEPS} visited nodes",
        span,
      ),
    )
  }
  Ok(())
}

///|
fn validate_produced_rq_expr_depth(
  root : @rq.Expr,
  max_depth : Int32,
  steps_ref : Array[Int32],
) -> Result[Unit, SemanticError] {
  match charge_produced_rq_step(steps_ref, root.span) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let stack : Array[(@rq.Expr, Int32)] = [(root, 1)]
  let push_expr = fn(
    expr : @rq.Expr,
    depth : Int32,
  ) -> Result[Unit, SemanticError] {
    match charge_produced_rq_step(steps_ref, expr.span) {
      Ok(_) => {
        stack.push((expr, depth))
        Ok(())
      }
      Err(e) => Err(e)
    }
  }
  while !stack.is_empty() {
    match stack.pop() {
      None => break
      Some((expr, d)) => {
        if d > max_depth {
          return Err(
            SemanticError::new(
              ExpansionStepsExceeded,
              "generated RQ expression nesting depth exceeds limit of \{max_depth}",
              expr.span,
              hint="simplify deeply chained variable or expression expansions",
            ),
          )
        }
        match expr.kind {
          ColumnRef(_) | Literal(_) | Param(_) => ()
          Unary(_, inner) | Cast(inner, _) =>
            match push_expr(inner, d + 1) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
          Binary(_, lhs, rhs) => {
            match push_expr(rhs, d + 1) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
            match push_expr(lhs, d + 1) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
          }
          BuiltinCall(_, args) | Array(args) => {
            let mut i = args.length() - 1
            while i >= 0 {
              match push_expr(args[i], d + 1) {
                Ok(_) => ()
                Err(e) => return Err(e)
              }
              i -= 1
            }
          }
          Case(branches, otherwise) => {
            match otherwise {
              Some(o) =>
                match push_expr(o, d + 1) {
                  Ok(_) => ()
                  Err(e) => return Err(e)
                }
              None => ()
            }
            for br in branches {
              let (cond, val) = br
              match push_expr(val, d + 1) {
                Ok(_) => ()
                Err(e) => return Err(e)
              }
              match push_expr(cond, d + 1) {
                Ok(_) => ()
                Err(e) => return Err(e)
              }
            }
          }
          SString(parts) | FString(parts) =>
            for part in parts {
              match part {
                Literal(_) =>
                  match charge_produced_rq_step(steps_ref, expr.span) {
                    Ok(_) => ()
                    Err(e) => return Err(e)
                  }
                Expr(inner, _) =>
                  match push_expr(inner, d + 1) {
                    Ok(_) => ()
                    Err(e) => return Err(e)
                  }
              }
            }
          Range(start_opt, end_opt) => {
            match end_opt {
              Some(e) =>
                match push_expr(e, d + 1) {
                  Ok(_) => ()
                  Err(err) => return Err(err)
                }
              None => ()
            }
            match start_opt {
              Some(s) =>
                match push_expr(s, d + 1) {
                  Ok(_) => ()
                  Err(err) => return Err(err)
                }
              None => ()
            }
          }
        }
      }
    }
  }
  Ok(())
}

///|
fn validate_produced_rq_transforms_depth(
  transforms : Array[@rq.Transform],
  rel_span : @syntax.Span,
  max_depth : Int32,
  steps_ref : Array[Int32],
) -> Result[Unit, SemanticError] {
  for tr in transforms {
    match charge_produced_rq_step(steps_ref, rel_span) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
    match tr {
      Compute(comp) => {
        match validate_produced_rq_expr_depth(comp.expr, max_depth, steps_ref) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
        match comp.window {
          Some(win) =>
            match win.frame {
              Some(frame) => {
                match frame.start {
                  Some(s) =>
                    match
                      validate_produced_rq_expr_depth(s, max_depth, steps_ref) {
                      Ok(_) => ()
                      Err(e) => return Err(e)
                    }
                  None => ()
                }
                match frame.end {
                  Some(e) =>
                    match
                      validate_produced_rq_expr_depth(e, max_depth, steps_ref) {
                      Ok(_) => ()
                      Err(err) => return Err(err)
                    }
                  None => ()
                }
              }
              None => ()
            }
          None => ()
        }
      }
      Filter(pred) =>
        match validate_produced_rq_expr_depth(pred, max_depth, steps_ref) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
      Take(tk) => {
        match tk.range_start {
          Some(s) =>
            match validate_produced_rq_expr_depth(s, max_depth, steps_ref) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
          None => ()
        }
        match tk.range_end {
          Some(e) =>
            match validate_produced_rq_expr_depth(e, max_depth, steps_ref) {
              Ok(_) => ()
              Err(err) => return Err(err)
            }
          None => ()
        }
      }
      Join(_, _, cond, _) =>
        match validate_produced_rq_expr_depth(cond, max_depth, steps_ref) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
      From(_) | Select(_) | Aggregate(_, _) | Sort(_) | SetOp(_, _, _, _) => ()
    }
  }
  Ok(())
}

///|
fn validate_produced_rq_relation_depth(
  rel : @rq.Relation,
  max_depth : Int32,
  steps_ref : Array[Int32],
) -> Result[Unit, SemanticError] {
  match charge_produced_rq_step(steps_ref, rel.span) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  match rel.kind {
    ExternRef(_) => Ok(())
    Literal(_, rows) => {
      for row in rows {
        match charge_produced_rq_step(steps_ref, rel.span) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
        for cell in row {
          match validate_produced_rq_expr_depth(cell, max_depth, steps_ref) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
        }
      }
      Ok(())
    }
    SString(parts) => {
      for part in parts {
        match charge_produced_rq_step(steps_ref, rel.span) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
        match part {
          Literal(_) => ()
          Expr(inner, _) =>
            match validate_produced_rq_expr_depth(inner, max_depth, steps_ref) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
        }
      }
      Ok(())
    }
    Pipeline(transforms) | Loop(_, _, transforms) =>
      validate_produced_rq_transforms_depth(
        transforms,
        rel.span,
        max_depth,
        steps_ref,
      )
  }
}

///|
fn validate_produced_rq_depth(
  query : @rq.Query,
  configured_limit : Int32,
) -> Result[Unit, SemanticError] {
  let max_depth = if configured_limit <= 0 {
    0
  } else if configured_limit > HARD_MAX_AST_DEPTH {
    HARD_MAX_AST_DEPTH
  } else {
    configured_limit
  }
  let steps_ref : Array[Int32] = [0]
  match
    validate_produced_rq_relation_depth(query.relation, max_depth, steps_ref) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  for tbl in query.tables {
    match
      validate_produced_rq_relation_depth(tbl.relation, max_depth, steps_ref) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
  }
  for col in query.columns {
    match charge_produced_rq_step(steps_ref, col.span) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
    match col.origin {
      Computed(expr, _) =>
        match validate_produced_rq_expr_depth(expr, max_depth, steps_ref) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
      _ => ()
    }
  }
  Ok(())
}

///|
/// Resolve a parsed `@syntax.Program` AST into a Relational Query IR using explicit limits and policy.
pub fn resolve_program_with_options(
  program : @syntax.Program,
  options : ResolveOptions,
) -> Result[@rq.Query, SemanticError] {
  resolve_program_with_options_and_schema_map(program, options, Map([]))
}

///|
fn resolve_program_with_options_and_schema_map(
  program : @syntax.Program,
  options : ResolveOptions,
  schema_columns : Map[String, Array[String]],
) -> Result[@rq.Query, SemanticError] {
  match
    validate_program_ast_depth(program, options.limits.parse.max_parse_depth) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let resolver = Resolver::new_with_schema_map(
    options.limits,
    options.policy,
    schema_columns,
  )
  let query = match resolver.resolve_program_inner(program) {
    Ok(q) => q
    Err(e) => return Err(e)
  }
  match
    validate_produced_rq_depth(query, options.limits.parse.max_parse_depth) {
    Ok(_) => Ok(query)
    Err(e) => Err(e)
  }
}

///|
/// Resolve a parsed `@syntax.Program` AST with an optional closed schema catalog.
pub fn resolve_program_with_schema(
  program : @syntax.Program,
  schema : SchemaCatalog,
) -> Result[@rq.Query, SemanticError] {
  resolve_program_with_schema_and_options(
    program,
    ResolveOptions::default(),
    schema,
  )
}

///|
/// Resolve a parsed `@syntax.Program` AST with explicit options and optional
/// closed schema catalog.
pub fn resolve_program_with_schema_and_options(
  program : @syntax.Program,
  options : ResolveOptions,
  schema : SchemaCatalog,
) -> Result[@rq.Query, SemanticError] {
  let schema_columns = match validated_schema_index(schema) {
    Ok(m) => m
    Err(e) =>
      return Err(
        SemanticError::new(
          InvalidArgument,
          "invalid_schema: \{e.message}",
          @syntax.Span::empty(0),
          hint="schema catalog validation failed",
        ),
      )
  }
  resolve_program_with_options_and_schema_map(program, options, schema_columns)
}

///|
/// Resolve a parsed `@syntax.Program` AST into a Relational Query IR.
pub fn resolve_program(
  program : @syntax.Program,
  limits? : @rq.CompileLimits,
) -> Result[@rq.Query, SemanticError] {
  let effective_limits = match limits {
    Some(l) => l
    None => @rq.CompileLimits::default()
  }
  resolve_program_with_options(program, {
    limits: effective_limits,
    policy: SemanticPolicy::default(),
  })
}

///|
fn Resolver::resolve_program_inner(
  self : Resolver,
  program : @syntax.Program,
) -> Result[@rq.Query, SemanticError] {
  let root_env = Env::new(None)
  let mut query_def = @rq.QueryDef::empty()
  for i, stmt in program.stmts {
    match stmt.kind {
      PrqlHeader(args) => {
        if i != 0 || !stmt.annotations.is_empty() {
          return Err(
            SemanticError::new(
              InvalidHeader,
              "the `prql` header is allowed only once, at the start of the program",
              stmt.span,
            ),
          )
        }
        match parse_prql_header(args, stmt.span) {
          Ok(updated) => query_def = updated
          Err(e) => return Err(e)
        }
      }
      VarDef(name, expr, var_kind) =>
        match self.register_var_def(root_env, name, expr, var_kind, stmt.span) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
      ModuleDef(mod_name, body_stmts) =>
        match self.register_module(root_env, mod_name, body_stmts, stmt.span) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
      TypeDef(type_name, ty_expr) =>
        match self.register_type_def(root_env, type_name, ty_expr, stmt.span) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
      Import(alias_opt, path) =>
        match self.register_import(root_env, alias_opt, path, stmt.span) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
      Query(expr) =>
        match self.register_var_def(root_env, "main", expr, Into, stmt.span) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
    }
  }
  // Pass 2: eagerly validate all declared `type` definitions (cycles, unknown types, non-type targets)
  // with memoization by `bid` so deep acyclic alias chains resolve in O(N) steps.
  for td in self.registered_type_defs {
    let (bid, tname, ty_expr, def_env, _) = td
    if self.resolved_types.contains(bid) {
      continue
    }
    match self.resolve_type_expr(ty_expr, def_env, [bid]) {
      Ok(resolved) =>
        self.resolved_types.set(bid, ExpAlias(bid, tname, resolved))
      Err(e) => return Err(e)
    }
  }
  let (main_id, query_expr, main_env) = match
    self.resolve_env_lookup(root_env, ["main"], program.span) {
    Ok(Some(User(Var(id, _, expr, _, venv, _)))) => (id, expr, venv)
    Ok(Some(_)) =>
      return Err(
        SemanticError::new(
          InvalidArgument,
          "the `main` declaration must be a relation",
          program.span,
        ),
      )
    Ok(None) =>
      return Err(
        SemanticError::new(
          MissingQuery,
          "program contains no main query pipeline",
          program.span,
          hint="add a query starting with `from <table>`",
        ),
      )
    Err(e) => return Err(e)
  }
  let ctx : EvalCtx = {
    env: main_env,
    active_calls: [],
    active_vars: [main_id],
  }
  let relation = match self.resolve_relation_expr(query_expr, ctx) {
    Ok(r) => r
    Err(e) => return Err(e)
  }
  Ok({ def: query_def, tables: self.tables, columns: self.columns, relation, })
}

///|
fn parse_prql_header(
  args : Array[@syntax.NamedArg],
  stmt_span : @syntax.Span,
) -> Result[@rq.QueryDef, SemanticError] {
  if args.is_empty() {
    return Err(
      SemanticError::new(
        InvalidHeader,
        "`prql` header directive must specify at least one attribute",
        stmt_span,
      ),
    )
  }
  let mut version = None
  let mut target = None
  let targets = supported_targets()
  for arg in args {
    match arg.name {
      "target" => {
        if target is Some(_) {
          return Err(
            SemanticError::new(
              InvalidHeader,
              "duplicate `target` attribute in `prql` header",
              arg.span,
            ),
          )
        }
        let target_str = match strip_parens(arg.value).kind {
          Ident(parts) => join_parts(parts)
          Literal(String(s)) | Literal(RawString(s)) => s
          _ =>
            return Err(
              SemanticError::new(
                InvalidHeader,
                "invalid `target` value in `prql` header; expected dialect path like `sql.postgres`",
                arg.value.span,
              ),
            )
        }
        if !targets.contains(target_str) {
          let sb = StringBuilder()
          sb.write_string("supported targets: ")
          for idx in 0..<targets.length() {
            if idx > 0 {
              sb.write_string(", ")
            }
            sb.write_string(targets[idx])
          }
          return Err(
            SemanticError::new(
              UnknownTarget,
              "unknown target dialect `\{target_str}`",
              arg.value.span,
              hint=sb.to_string(),
            ),
          )
        }
        target = Some(target_str)
      }
      "version" => {
        if version is Some(_) {
          return Err(
            SemanticError::new(
              InvalidHeader,
              "duplicate `version` attribute in `prql` header",
              arg.span,
            ),
          )
        }
        let ver_str = match strip_parens(arg.value).kind {
          Literal(String(s)) | Literal(RawString(s)) => s
          _ =>
            return Err(
              SemanticError::new(
                InvalidHeader,
                "invalid `version` value in `prql` header; expected string literal like `\"0.13\"`",
                arg.value.span,
              ),
            )
        }
        match matches_prql_version_req(ver_str) {
          Some(true) => ()
          Some(false) =>
            return Err(
              SemanticError::new(
                InvalidHeader,
                "PRQL 0.13.14 does not satisfy version requirement `\{ver_str}`",
                arg.value.span,
              ),
            )
          None =>
            return Err(
              SemanticError::new(
                InvalidHeader,
                "invalid PRQL version requirement `\{ver_str}`",
                arg.value.span,
              ),
            )
        }
        version = Some(ver_str)
      }
      other =>
        return Err(
          SemanticError::new(
            InvalidHeader,
            "unknown `prql` header attribute `\{other}`",
            arg.span,
            hint="supported header attributes are `target` and `version`",
          ),
        )
    }
  }
  Ok({ version, target, other: [], })
}

///|
/// A missing component compares equal for an exact or relational comparator.
/// Cargo treats a bare version as a caret comparator and a bare wildcard as
/// a requirement that can only appear on its own.
fn matches_prql_version_req(requirement : String) -> Bool? {
  let requirement = requirement.trim(chars=" ")
  if is_version_wildcard(requirement) {
    return Some(true)
  }
  let mut matches = true
  let mut count = 0
  for part in requirement.split(",") {
    count += 1
    if count > 32 {
      return None
    }
    match matches_prql_version_comparator(part.trim(chars=" ")) {
      Some(ok) => matches = matches && ok
      None => return None
    }
  }
  Some(matches)
}

///|
fn is_version_wildcard(part : StringView) -> Bool {
  part == "*" || part == "x" || part == "X"
}

///|
fn parse_version_number(part : StringView) -> UInt64? {
  if part.is_empty() || (part.length() > 1 && part.has_prefix("0")) {
    return None
  }
  let mut value = 0UL
  for digit in part {
    if digit < '0' || digit > '9' {
      return None
    }
    let n = (digit.to_int() - '0'.to_int()).to_uint64()
    if value > (18446744073709551615UL - n) / 10UL {
      return None
    }
    value = value * 10UL + n
  }
  Some(value)
}

///|
fn valid_version_identifiers(parts : StringView, prerelease~ : Bool) -> Bool {
  for ident in parts.split(".") {
    if ident.is_empty() {
      return false
    }
    let mut numeric = true
    for ch in ident {
      match ch {
        '0'..<='9' => ()
        'a'..<='z' | 'A'..<='Z' | '-' => numeric = false
        _ => return false
      }
    }
    if prerelease && numeric && ident.length() > 1 && ident.has_prefix("0") {
      return false
    }
  }
  true
}

///|
fn matches_prql_version_comparator(input : StringView) -> Bool? {
  let mut op = ""
  let mut version = input
  for prefix in [">=", "<=", ">", "<", "=", "~", "^"] {
    if input.strip_prefix(prefix) is Some(rest) {
      op = prefix
      version = rest.trim_start(chars=" ")
      break
    }
  }
  let (version, build) = match version.split_once("+") {
    Some((base, build)) => (base, Some(build))
    None => (version, None)
  }
  let (version, pre) = match version.split_once("-") {
    Some((base, pre)) => (base, Some(pre))
    None => (version, None)
  }
  let components = version.split(".").take(4).collect()
  guard components is [major_part, ..] else { return None }
  guard parse_version_number(major_part) is Some(major) else { return None }
  let mut minor = None
  let mut patch = None
  match components {
    [_] => ()
    [_, m] | [_, m, _] => {
      if !is_version_wildcard(m) {
        guard parse_version_number(m) is Some(n) else { return None }
        minor = Some(n)
      }
      if components is [_, _, p] && !is_version_wildcard(p) {
        guard minor is Some(_) && parse_version_number(p) is Some(n) else {
          return None
        }
        patch = Some(n)
      }
    }
    _ => return None
  }
  if (pre is Some(_) || build is Some(_)) && patch is None {
    return None
  }
  if pre is Some(p) && !valid_version_identifiers(p, prerelease=true) {
    return None
  }
  if build is Some(b) && !valid_version_identifiers(b, prerelease=false) {
    return None
  }
  // Compare against the stable PRQL 0.13.14 baseline. A stable release
  // sorts after every prerelease with the same version numbers.
  let major_cmp = 0UL.compare(major)
  let minor_cmp = 13UL.compare(minor.unwrap_or(13UL))
  let patch_cmp = 14UL.compare(patch.unwrap_or(14UL))
  let cmp = if major_cmp != 0 {
    major_cmp
  } else if minor_cmp != 0 {
    minor_cmp
  } else if patch_cmp != 0 {
    patch_cmp
  } else if pre is Some(_) {
    1
  } else {
    0
  }
  if op == "" &&
    (
      (components is [_, _, _] && patch is None) ||
      (components is [_, _] && minor is None)
    ) {
    op = "="
  }
  Some(
    match op {
      "=" => cmp == 0
      ">=" => cmp >= 0
      "<=" => cmp <= 0
      ">" => cmp > 0
      "<" => cmp < 0
      // For 0.13.14, caret and tilde both require matching any supplied
      // minor and meeting the lower version bound.
      _ => major_cmp == 0 && minor_cmp == 0 && cmp >= 0
    },
  )
}
