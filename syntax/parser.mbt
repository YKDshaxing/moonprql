///|
priv struct Parser {
  tokens : Array[Token]
  limits : ParseLimits
  mut pos : Int32
  mut depth : Int32
  mut node_count : Int32
  mut token_count : Int32
}

///|
fn Parser::new(
  tokens : Array[Token],
  limits : ParseLimits,
  initial_token_count~ : Int32 = 0,
) -> Parser {
  let real_tokens = if initial_token_count > 0 {
    initial_token_count
  } else if tokens.length() > 0 && tokens[tokens.length() - 1].kind == Eof {
    tokens.length() - 1
  } else {
    tokens.length()
  }
  { tokens, limits, pos: 0, depth: 0, node_count: 0, token_count: real_tokens, }
}

///|
fn Parser::peek(self : Parser, delta : Int32) -> Token {
  let idx = self.pos + delta
  if idx >= 0 && idx < self.tokens.length() {
    self.tokens[idx]
  } else {
    self.tokens[self.tokens.length() - 1]
  }
}

///|
fn Parser::current(self : Parser) -> Token {
  self.peek(0)
}

///|
fn Parser::advance(self : Parser) -> Token {
  let tok = self.current()
  if self.pos + 1 < self.tokens.length() {
    self.pos += 1
  }
  tok
}

///|
fn Parser::skip_newlines(self : Parser) -> Unit {
  while self.current().kind == Newline {
    let _ = self.advance()
  }
}

///|
fn Parser::peek_non_newline(self : Parser) -> Token {
  let mut delta = 0
  while self.peek(delta).kind == Newline {
    delta += 1
  }
  self.peek(delta)
}

///|
/// Platform-independent hard ceiling on parse and AST structural nesting depth
/// to prevent host call-stack overflows even when callers raise `max_parse_depth`.
const HARD_MAX_PARSE_DEPTH : Int32 = 512

///|
fn effective_parse_depth(configured : Int32) -> Int32 {
  if configured <= 0 {
    0
  } else if configured > HARD_MAX_PARSE_DEPTH {
    HARD_MAX_PARSE_DEPTH
  } else {
    configured
  }
}

///|
fn Parser::effective_max_depth(self : Parser) -> Int32 {
  effective_parse_depth(self.limits.max_parse_depth)
}

///|
fn Parser::enter_depth(self : Parser, span : Span) -> Result[Unit, SyntaxError] {
  let max_depth = self.effective_max_depth()
  self.depth += 1
  if self.depth > max_depth {
    return Err(
      SyntaxError::new(
        ParseDepthExceeded,
        "nesting depth exceeds limit of \{max_depth}",
        span,
      ),
    )
  }
  Ok(())
}

///|
fn Parser::leave_depth(self : Parser) -> Unit {
  if self.depth > 0 {
    self.depth -= 1
  }
}

///|
fn Parser::make_expr(
  self : Parser,
  kind : ExprKind,
  span : Span,
) -> Result[Expr, SyntaxError] {
  self.node_count += 1
  if self.node_count > self.limits.max_ast_nodes {
    return Err(
      SyntaxError::new(
        TooManyAstNodes,
        "AST node count exceeds limit of \{self.limits.max_ast_nodes}",
        span,
      ),
    )
  }
  Ok({ kind, span, })
}

///|
fn Parser::expect(
  self : Parser,
  expected : TokenKind,
) -> Result[Token, SyntaxError] {
  let tok = self.current()
  if tok.kind == expected {
    Ok(self.advance())
  } else {
    Err(
      SyntaxError::new(
        ExpectedToken,
        "expected \{expected.describe()}, found \{tok.kind.describe()}",
        tok.span,
      ),
    )
  }
}

///|
fn token_ident_name(kind : TokenKind) -> String? {
  match kind {
    Ident(s) => Some(s)
    QuotedIdent(s) => Some(s)
    _ => None
  }
}

///|
fn is_statement_keyword_start(parser : Parser, offset : Int32) -> Bool {
  let tok = parser.peek(offset)
  match tok.kind {
    Let | Type | Import | AnnotateStart => true
    Ident("prql") =>
      match (parser.peek(offset + 1).kind, parser.peek(offset + 2).kind) {
        (Ident(_), Colon) | (QuotedIdent(_), Colon) => true
        _ => false
      }
    Ident("module") =>
      match (parser.peek(offset + 1).kind, parser.peek(offset + 2).kind) {
        (Ident(_), LBrace) | (QuotedIdent(_), LBrace) => true
        _ => false
      }
    _ => false
  }
}

///|
fn Parser::parse_annotations(
  self : Parser,
) -> Result[Array[Annotation], SyntaxError] {
  let anns : Array[Annotation] = []
  while self.current().kind == AnnotateStart {
    let start_tok = self.advance()
    match self.enter_depth(start_tok.span) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
    let ann_res = self.parse_single_annotation(start_tok.span)
    self.leave_depth()
    match ann_res {
      Ok(ann) => anns.push(ann)
      Err(e) => return Err(e)
    }
    self.skip_newlines()
  }
  Ok(anns)
}

///|
fn Parser::parse_single_annotation(
  self : Parser,
  start_span : Span,
) -> Result[Annotation, SyntaxError] {
  self.skip_newlines()
  let items : Array[Expr] = []
  while self.current().kind != RBrace && self.current().kind != Eof {
    match self.parse_tuple_item() {
      Ok(item) => items.push(item)
      Err(e) => return Err(e)
    }
    if self.current().kind == Comma {
      let _ = self.advance()
      self.skip_newlines()
    } else if self.current().kind == Newline {
      self.skip_newlines()
    } else {
      break
    }
  }
  let end_tok = match self.expect(RBrace) {
    Ok(t) => t
    Err(e) => return Err(e)
  }
  let ann_span = start_span.merge(end_tok.span)
  let expr = if items.length() == 1 {
    items[0]
  } else {
    match self.make_expr(Tuple(items), ann_span) {
      Ok(e) => e
      Err(e) => return Err(e)
    }
  }
  Ok({ expr, span: ann_span, })
}

///|
priv enum AstDepthWork {
  StmtNode(Stmt, Int32)
  ExprNode(Expr, Int32)
  TypeNode(TypeExpr, Int32)
}

///|
const HARD_MAX_AST_TRAVERSAL_STEPS : Int32 = 500_000

///|
/// Iterative O(N) structural height guard over the complete PL AST (where N is
/// expanded visited nodes, bounded by `HARD_MAX_AST_TRAVERSAL_STEPS` and charged
/// on push so wide hand-constructed nodes cannot overshoot the workstack budget).
/// Prevents deeply nested left-associative binary chains (e.g. 15,000 `+` ops)
/// from bypassing parser recursion depth while preserving exact associativity.
fn validate_program_depth(
  program : Program,
  configured_limit : Int32,
) -> Result[Unit, SyntaxError] {
  let max_depth = effective_parse_depth(configured_limit)
  let stack : Array[AstDepthWork] = []
  let steps_ref : Array[Int32] = [0]
  let push_work = fn(
    item : AstDepthWork,
    span : Span,
  ) -> Result[Unit, SyntaxError] {
    steps_ref[0] += 1
    if steps_ref[0] > HARD_MAX_AST_TRAVERSAL_STEPS {
      return Err(
        SyntaxError::new(
          TooManyAstNodes,
          "AST traversal exceeds safety budget of \{HARD_MAX_AST_TRAVERSAL_STEPS} visited nodes",
          span,
        ),
      )
    }
    stack.push(item)
    Ok(())
  }
  let mut i = program.stmts.length() - 1
  while i >= 0 {
    match push_work(StmtNode(program.stmts[i], 1), program.span) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
    i -= 1
  }
  while !stack.is_empty() {
    match stack.pop() {
      None => break
      Some(StmtNode(stmt, d)) => {
        if d > max_depth {
          return Err(
            SyntaxError::new(
              ParseDepthExceeded,
              "AST nesting depth exceeds limit of \{max_depth}",
              stmt.span,
            ),
          )
        }
        for ann in stmt.annotations {
          match push_work(ExprNode(ann.expr, d + 1), stmt.span) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
        }
        match stmt.kind {
          PrqlHeader(args) =>
            for na in args {
              match push_work(ExprNode(na.value, d + 1), stmt.span) {
                Ok(_) => ()
                Err(e) => return Err(e)
              }
            }
          VarDef(_, expr, _) | Query(expr) =>
            match push_work(ExprNode(expr, d + 1), stmt.span) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
          ModuleDef(_, body) => {
            let mut j = body.length() - 1
            while j >= 0 {
              match push_work(StmtNode(body[j], d + 1), stmt.span) {
                Ok(_) => ()
                Err(e) => return Err(e)
              }
              j -= 1
            }
          }
          TypeDef(_, ty) =>
            match push_work(TypeNode(ty, d + 1), stmt.span) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
          Import(_, _) => ()
        }
      }
      Some(TypeNode(ty, d)) => {
        if d > max_depth {
          return Err(
            SyntaxError::new(
              ParseDepthExceeded,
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
                  match push_work(TypeNode(fty, d + 1), ty.span) {
                    Ok(_) => ()
                    Err(e) => return Err(e)
                  }
                Wildcard => ()
              }
            }
          Array(Some(elem)) =>
            match push_work(TypeNode(elem, d + 1), ty.span) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
          Array(None) => ()
          Func(params_opt, ret_opt) => {
            match params_opt {
              Some(ps) =>
                for p in ps {
                  match push_work(TypeNode(p, d + 1), ty.span) {
                    Ok(_) => ()
                    Err(e) => return Err(e)
                  }
                }
              None => ()
            }
            match ret_opt {
              Some(r) =>
                match push_work(TypeNode(r, d + 1), ty.span) {
                  Ok(_) => ()
                  Err(e) => return Err(e)
                }
              None => ()
            }
          }
        }
      }
      Some(ExprNode(expr, d)) => {
        if d > max_depth {
          return Err(
            SyntaxError::new(
              ParseDepthExceeded,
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
                  match push_work(ExprNode(inner, d + 1), expr.span) {
                    Ok(_) => ()
                    Err(e) => return Err(e)
                  }
              }
            }
          Unary(_, inner) | Assign(_, inner) | Paren(inner) =>
            match push_work(ExprNode(inner, d + 1), expr.span) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
          Binary(_, lhs, rhs) => {
            match push_work(ExprNode(rhs, d + 1), expr.span) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
            match push_work(ExprNode(lhs, d + 1), expr.span) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
          }
          Range(start_opt, end_opt) => {
            match end_opt {
              Some(e) =>
                match push_work(ExprNode(e, d + 1), expr.span) {
                  Ok(_) => ()
                  Err(err) => return Err(err)
                }
              None => ()
            }
            match start_opt {
              Some(s) =>
                match push_work(ExprNode(s, d + 1), expr.span) {
                  Ok(_) => ()
                  Err(err) => return Err(err)
                }
              None => ()
            }
          }
          Tuple(items) | Array(items) | Pipeline(items) => {
            let mut j = items.length() - 1
            while j >= 0 {
              match push_work(ExprNode(items[j], d + 1), expr.span) {
                Ok(_) => ()
                Err(e) => return Err(e)
              }
              j -= 1
            }
          }
          FuncCall(callee, args, named_args) => {
            for na in named_args {
              match push_work(ExprNode(na.value, d + 1), expr.span) {
                Ok(_) => ()
                Err(e) => return Err(e)
              }
            }
            let mut j = args.length() - 1
            while j >= 0 {
              match push_work(ExprNode(args[j], d + 1), expr.span) {
                Ok(_) => ()
                Err(e) => return Err(e)
              }
              j -= 1
            }
            match push_work(ExprNode(callee, d + 1), expr.span) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
          }
          Func(pos_params, named_params, _, body) => {
            match push_work(ExprNode(body, d + 1), expr.span) {
              Ok(_) => ()
              Err(e) => return Err(e)
            }
            for p in named_params {
              match p.default_value {
                Some(dv) =>
                  match push_work(ExprNode(dv, d + 1), expr.span) {
                    Ok(_) => ()
                    Err(e) => return Err(e)
                  }
                None => ()
              }
            }
            for p in pos_params {
              match p.default_value {
                Some(dv) =>
                  match push_work(ExprNode(dv, d + 1), expr.span) {
                    Ok(_) => ()
                    Err(e) => return Err(e)
                  }
                None => ()
              }
            }
          }
          Case(branches) =>
            for br in branches {
              match push_work(ExprNode(br.value, d + 1), expr.span) {
                Ok(_) => ()
                Err(e) => return Err(e)
              }
              match push_work(ExprNode(br.condition, d + 1), expr.span) {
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
fn Parser::parse_program(
  self : Parser,
  comments : Array[Comment],
) -> Result[Program, SyntaxError] {
  let start_span = self.current().span
  let stmts = match self.parse_stmt_list(false) {
    Ok(s) => s
    Err(e) => return Err(e)
  }
  if self.current().kind != Eof {
    let tok = self.current()
    return Err(
      SyntaxError::new(
        UnexpectedToken,
        "unexpected \{tok.kind.describe()} at top level",
        tok.span,
      ),
    )
  }
  let end_span = if stmts.is_empty() {
    self.current().span
  } else {
    stmts[stmts.length() - 1].span
  }
  let full_span = if stmts.is_empty() {
    start_span.merge(end_span)
  } else {
    stmts[0].span.merge(end_span)
  }
  let program : Program = { stmts, comments, span: full_span, }
  match validate_program_depth(program, self.limits.max_parse_depth) {
    Ok(_) => Ok(program)
    Err(e) => Err(e)
  }
}

///|
fn Parser::parse_stmt_list(
  self : Parser,
  stop_at_rbrace : Bool,
) -> Result[Array[Stmt], SyntaxError] {
  let stmts : Array[Stmt] = []
  self.skip_newlines()
  while self.current().kind != Eof {
    if stop_at_rbrace && self.current().kind == RBrace {
      break
    }
    match self.parse_stmt(stop_at_rbrace, !stop_at_rbrace && stmts.is_empty()) {
      Ok(stmt) => stmts.push(stmt)
      Err(e) => return Err(e)
    }
    self.skip_newlines()
  }
  Ok(stmts)
}

///|
fn Parser::parse_stmt(
  self : Parser,
  in_module : Bool,
  allow_header : Bool,
) -> Result[Stmt, SyntaxError] {
  let anns = match self.parse_annotations() {
    Ok(a) => a
    Err(e) => return Err(e)
  }
  let start_span = if anns.is_empty() {
    self.current().span
  } else {
    anns[0].span
  }
  // 1. `prql target:sql.postgres version:"0.13"`
  if self.current().kind == Ident("prql") {
    match (self.peek(1).kind, self.peek(2).kind) {
      (Ident(_), Colon) | (QuotedIdent(_), Colon) => {
        if !allow_header || !anns.is_empty() {
          return Err(
            SyntaxError::new(
              InvalidStatement,
              "the `prql` header is allowed only once, at the start of the program",
              self.current().span,
            ),
          )
        }
        let head_tok = self.advance()
        let args : Array[NamedArg] = []
        let mut end_span = head_tok.span
        while self.current().kind != Newline && self.current().kind != Eof {
          if in_module && self.current().kind == RBrace {
            break
          }
          match token_ident_name(self.current().kind) {
            Some(name) if self.peek(1).kind == Colon => {
              let name_tok = self.advance()
              let _ = self.advance() // consume ':'
              match self.parse_binary_expr(1, true, false) {
                Ok(val) => {
                  let arg_span = name_tok.span.merge(val.span)
                  end_span = arg_span
                  args.push({ name, value: val, span: arg_span, })
                }
                Err(e) => return Err(e)
              }
            }
            _ => {
              let tok = self.current()
              return Err(
                SyntaxError::new(
                  InvalidStatement,
                  "expected named header argument like `target:sql.postgres`, found \{tok.kind.describe()}",
                  tok.span,
                ),
              )
            }
          }
        }
        return Ok({
          kind: PrqlHeader(args),
          annotations: anns,
          span: start_span.merge(end_span),
        })
      }
      _ => ()
    }
  }
  // 2. `let name = expr`
  if self.current().kind == Let {
    let _ = self.advance()
    let name = match token_ident_name(self.current().kind) {
      Some(n) => {
        let _ = self.advance()
        n
      }
      None => {
        let tok = self.current()
        return Err(
          SyntaxError::new(
            InvalidStatement,
            "expected binding name after `let`, found \{tok.kind.describe()}",
            tok.span,
          ),
        )
      }
    }
    match self.expect(Assign) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
    // Allow line break after `=` before parenthesized/braced/bracketed or piped RHS.
    if self.current().kind == Newline {
      self.skip_newlines()
    }
    let rhs = match self.parse_inline_pipeline() {
      Ok(e) => e
      Err(e) => return Err(e)
    }
    return Ok({
      kind: VarDef(name, rhs, Let),
      annotations: anns,
      span: start_span.merge(rhs.span),
    })
  }
  // 3. `type name = <TypeExpr>`
  if self.current().kind == Type {
    return self.parse_type_def(anns, start_span, in_module)
  }
  // 4. `import [alias =] path.to.item`
  if self.current().kind == Import {
    return self.parse_import_stmt(anns, start_span, in_module)
  }
  // 5. `module name { ... }`
  if self.current().kind == Ident("module") {
    match (self.peek(1).kind, self.peek(2).kind) {
      (Ident(mod_name), LBrace) | (QuotedIdent(mod_name), LBrace) => {
        let _ = self.advance()
        let _ = self.advance()
        let _ = self.advance() // '{'
        match self.enter_depth(start_span) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
        let inner = self.parse_stmt_list(true)
        self.leave_depth()
        let body = match inner {
          Ok(s) => s
          Err(e) => return Err(e)
        }
        let close_tok = match self.expect(RBrace) {
          Ok(t) => t
          Err(e) => return Err(e)
        }
        return Ok({
          kind: ModuleDef(mod_name, body),
          annotations: anns,
          span: start_span.merge(close_tok.span),
        })
      }
      _ => ()
    }
  }
  // 6. Query pipeline (or `... | into name` variable definition)
  self.parse_query_stmt(anns, start_span, in_module)
}

///|
fn Parser::make_type_expr(
  self : Parser,
  kind : TypeExprKind,
  span : Span,
) -> Result[TypeExpr, SyntaxError] {
  self.node_count += 1
  if self.node_count > self.limits.max_ast_nodes {
    return Err(
      SyntaxError::new(
        TooManyAstNodes,
        "AST node count exceeds limit of \{self.limits.max_ast_nodes}",
        span,
      ),
    )
  }
  Ok({ kind, span, })
}

///|
fn can_start_type_atom(kind : TokenKind) -> Bool {
  match kind {
    Ident(_) | QuotedIdent(_) | LBrace | LBracket => true
    _ => false
  }
}

///|
fn Parser::parse_type_expr(self : Parser) -> Result[TypeExpr, SyntaxError] {
  self.parse_type_expr_inner(true)
}

///|
fn Parser::parse_type_expr_inner(
  self : Parser,
  allow_func_sig : Bool,
) -> Result[TypeExpr, SyntaxError] {
  match self.enter_depth(self.current().span) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let res = self.parse_type_expr_body(allow_func_sig)
  self.leave_depth()
  res
}

///|
fn Parser::parse_type_expr_body(
  self : Parser,
  allow_func_sig : Bool,
) -> Result[TypeExpr, SyntaxError] {
  let tok = self.current()
  match tok.kind {
    LBrace => {
      let open_tok = self.advance()
      let fields : Array[TypeTupleField] = []
      let mut saw_wildcard = false
      self.skip_newlines()
      while self.current().kind != RBrace && self.current().kind != Eof {
        if saw_wildcard {
          return Err(
            SyntaxError::new(
              InvalidStatement,
              "tuple type wildcard `..` must be the last field",
              self.current().span,
            ),
          )
        }
        if self.current().kind == Range {
          let _ = self.advance()
          fields.push(Wildcard)
          saw_wildcard = true
        } else {
          match token_ident_name(self.current().kind) {
            Some(field_name) if self.peek(1).kind == Assign => {
              let _ = self.advance()
              let _ = self.advance() // '='
              let field_ty = match self.parse_type_expr() {
                Ok(t) => t
                Err(e) => return Err(e)
              }
              fields.push(Single(Some(field_name), field_ty))
            }
            _ => {
              let field_ty = match self.parse_type_expr() {
                Ok(t) => t
                Err(e) => return Err(e)
              }
              fields.push(Single(None, field_ty))
            }
          }
        }
        if self.current().kind == Comma {
          let _ = self.advance()
          self.skip_newlines()
        } else if self.current().kind == Newline {
          self.skip_newlines()
        } else {
          break
        }
      }
      let close_tok = match self.expect(RBrace) {
        Ok(t) => t
        Err(e) => return Err(e)
      }
      self.make_type_expr(Tuple(fields), open_tok.span.merge(close_tok.span))
    }
    LBracket => {
      let open_tok = self.advance()
      self.skip_newlines()
      if self.current().kind == RBracket {
        let close_tok = self.advance()
        return self.make_type_expr(
          Array(None),
          open_tok.span.merge(close_tok.span),
        )
      }
      let elem_ty = match self.parse_type_expr() {
        Ok(t) => t
        Err(e) => return Err(e)
      }
      self.skip_newlines()
      let close_tok = match self.expect(RBracket) {
        Ok(t) => t
        Err(e) => return Err(e)
      }
      self.make_type_expr(
        Array(Some(elem_ty)),
        open_tok.span.merge(close_tok.span),
      )
    }
    Ident("func") => {
      let func_tok = self.advance()
      if !allow_func_sig {
        return self.make_type_expr(Func(None, None), func_tok.span)
      }
      if self.current().kind == Arrow {
        let _ = self.advance()
        let ret_ty = match self.parse_type_expr() {
          Ok(t) => t
          Err(e) => return Err(e)
        }
        return self.make_type_expr(
          Func(Some([]), Some(ret_ty)),
          func_tok.span.merge(ret_ty.span),
        )
      }
      if can_start_type_atom(self.current().kind) {
        let params : Array[TypeExpr] = []
        while can_start_type_atom(self.current().kind) {
          let pty = match self.parse_type_expr_inner(false) {
            Ok(t) => t
            Err(e) => return Err(e)
          }
          params.push(pty)
        }
        match self.expect(Arrow) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
        let ret_ty = match self.parse_type_expr() {
          Ok(t) => t
          Err(e) => return Err(e)
        }
        return self.make_type_expr(
          Func(Some(params), Some(ret_ty)),
          func_tok.span.merge(ret_ty.span),
        )
      }
      self.make_type_expr(Func(None, None), func_tok.span)
    }
    Ident(s) | QuotedIdent(s) => {
      let first_tok = self.advance()
      let parts : Array[String] = [s]
      let mut end_span = first_tok.span
      while self.current().kind == Dot {
        let dot_tok = self.advance()
        let seg_tok = self.current()
        match token_ident_name(seg_tok.kind) {
          Some(seg) => {
            let _ = self.advance()
            parts.push(seg)
            end_span = seg_tok.span
          }
          None =>
            return Err(
              SyntaxError::new(
                ExpectedToken,
                "expected type name segment after `.`, found \{seg_tok.kind.describe()}",
                dot_tok.span.merge(seg_tok.span),
              ),
            )
        }
      }
      self.make_type_expr(Named(parts), first_tok.span.merge(end_span))
    }
    _ =>
      Err(
        SyntaxError::new(
          UnexpectedToken,
          "expected type expression, found \{tok.kind.describe()}",
          tok.span,
        ),
      )
  }
}

///|
fn Parser::parse_type_def(
  self : Parser,
  anns : Array[Annotation],
  start_span : Span,
  in_module : Bool,
) -> Result[Stmt, SyntaxError] {
  let _ = self.advance() // consume `type`
  let name = match token_ident_name(self.current().kind) {
    Some(n) => {
      let _ = self.advance()
      n
    }
    None => {
      let tok = self.current()
      return Err(
        SyntaxError::new(
          InvalidStatement,
          "expected type name after `type`, found \{tok.kind.describe()}",
          tok.span,
        ),
      )
    }
  }
  match self.expect(Assign) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let rhs = match self.parse_type_expr() {
    Ok(t) => t
    Err(e) => return Err(e)
  }
  if self.current().kind != Newline &&
    self.current().kind != Eof &&
    !(in_module && self.current().kind == RBrace) {
    let tok = self.current()
    return Err(
      SyntaxError::new(
        InvalidStatement,
        "unexpected \{tok.kind.describe()} after type definition `\{name}`",
        tok.span,
      ),
    )
  }
  Ok({
    kind: TypeDef(name, rhs),
    annotations: anns,
    span: start_span.merge(rhs.span),
  })
}

///|
fn Parser::parse_import_stmt(
  self : Parser,
  anns : Array[Annotation],
  start_span : Span,
  in_module : Bool,
) -> Result[Stmt, SyntaxError] {
  let _ = self.advance() // consume `import`
  let alias_opt : String? = match token_ident_name(self.current().kind) {
    Some(a) if self.peek(1).kind == Assign => {
      let _ = self.advance()
      let _ = self.advance() // '='
      Some(a)
    }
    _ => None
  }
  let first_tok = self.current()
  let first_seg = match token_ident_name(first_tok.kind) {
    Some(s) => {
      let _ = self.advance()
      s
    }
    None =>
      return Err(
        SyntaxError::new(
          InvalidStatement,
          "expected module or symbol path after `import`, found \{first_tok.kind.describe()}",
          first_tok.span,
        ),
      )
  }
  let parts : Array[String] = [first_seg]
  let mut end_span = first_tok.span
  let mut saw_star = false
  while self.current().kind == Dot {
    let dot_tok = self.advance()
    if saw_star {
      return Err(
        SyntaxError::new(
          InvalidStatement,
          "unexpected `.` after `*` in `import` path",
          dot_tok.span,
        ),
      )
    }
    let seg_tok = self.current()
    match seg_tok.kind {
      Ident(s) | QuotedIdent(s) => {
        let _ = self.advance()
        parts.push(s)
        end_span = seg_tok.span
      }
      Star => {
        let _ = self.advance()
        parts.push("*")
        end_span = seg_tok.span
        saw_star = true
      }
      _ =>
        return Err(
          SyntaxError::new(
            ExpectedToken,
            "expected identifier after `.` in `import` path, found \{seg_tok.kind.describe()}",
            dot_tok.span.merge(seg_tok.span),
          ),
        )
    }
  }
  if self.current().kind != Newline &&
    self.current().kind != Eof &&
    !(in_module && self.current().kind == RBrace) {
    let tok = self.current()
    return Err(
      SyntaxError::new(
        InvalidStatement,
        "unexpected \{tok.kind.describe()} after `import` statement",
        tok.span,
      ),
    )
  }
  Ok({
    kind: Import(alias_opt, parts),
    annotations: anns,
    span: start_span.merge(end_span),
  })
}

///|
fn Parser::parse_query_stmt(
  self : Parser,
  anns : Array[Annotation],
  start_span : Span,
  in_module : Bool,
) -> Result[Stmt, SyntaxError] {
  let stages : Array[Expr] = []
  let first = match self.parse_stage_expr(false) {
    Ok(e) => e
    Err(e) => return Err(e)
  }
  stages.push(first)
  while true {
    if self.current().kind == Pipe {
      let pipe_tok = self.advance()
      self.skip_newlines()
      if self.current().kind == Eof ||
        (in_module && self.current().kind == RBrace) {
        return Err(
          SyntaxError::new(
            InvalidPipe,
            "trailing `|` without a following pipeline stage",
            pipe_tok.span,
          ),
        )
      }
      match self.try_parse_into_stage() {
        Some(Ok((name, into_span))) => {
          let value_expr = match self.collapse_pipeline(stages) {
            Ok(e) => e
            Err(e) => return Err(e)
          }
          return Ok({
            kind: VarDef(name, value_expr, Into),
            annotations: anns,
            span: start_span.merge(into_span),
          })
        }
        Some(Err(e)) => return Err(e)
        None => ()
      }
      match self.parse_stage_expr(false) {
        Ok(stage) => stages.push(stage)
        Err(e) => return Err(e)
      }
      continue
    }
    if self.current().kind == Newline {
      // Look ahead past newlines to see if the pipeline continues.
      let mut delta = 0
      while self.peek(delta).kind == Newline {
        delta += 1
      }
      let next = self.peek(delta)
      if next.kind == Eof || (in_module && next.kind == RBrace) {
        break
      }
      if next.kind == Pipe {
        self.skip_newlines()
        continue
      }
      // A new top-level statement keyword terminates the current query pipeline.
      if is_statement_keyword_start(self, delta) {
        break
      }
      // A new `from` starts a separate statement, including after one newline.
      if next.kind == Ident("from") {
        break
      }
      self.skip_newlines()
      match self.try_parse_into_stage() {
        Some(Ok((name, into_span))) => {
          let value_expr = match self.collapse_pipeline(stages) {
            Ok(e) => e
            Err(e) => return Err(e)
          }
          return Ok({
            kind: VarDef(name, value_expr, Into),
            annotations: anns,
            span: start_span.merge(into_span),
          })
        }
        Some(Err(e)) => return Err(e)
        None => ()
      }
      match self.parse_stage_expr(false) {
        Ok(stage) => stages.push(stage)
        Err(e) => return Err(e)
      }
      continue
    }
    break
  }
  let expr = match self.collapse_pipeline(stages) {
    Ok(e) => e
    Err(e) => return Err(e)
  }
  Ok({
    kind: Query(expr),
    annotations: anns,
    span: start_span.merge(expr.span),
  })
}

///|
fn Parser::try_parse_into_stage(
  self : Parser,
) -> Result[(String, Span), SyntaxError]? {
  if self.current().kind != Ident("into") {
    return None
  }
  match token_ident_name(self.peek(1).kind) {
    Some(name) => {
      let into_tok = self.advance()
      let name_tok = self.advance()
      // Ensure nothing unexpected trails on the same line after `into name`.
      if self.current().kind != Newline &&
        self.current().kind != Eof &&
        self.current().kind != RBrace {
        return Some(
          Err(
            SyntaxError::new(
              InvalidStatement,
              "unexpected \{self.current().kind.describe()} after `into \{name}`",
              self.current().span,
            ),
          ),
        )
      }
      Some(Ok((name, into_tok.span.merge(name_tok.span))))
    }
    None => None
  }
}

///|
fn Parser::collapse_pipeline(
  self : Parser,
  stages : Array[Expr],
) -> Result[Expr, SyntaxError] {
  if stages.length() == 1 {
    Ok(stages[0])
  } else {
    let span = stages[0].span.merge(stages[stages.length() - 1].span)
    self.make_expr(Pipeline(stages), span)
  }
}

///|
/// Parse an inline expression with optional explicit `|` pipeline continuation
/// (used in `let` RHS, tuple items, array items, and `case` branches).
fn Parser::parse_inline_pipeline(self : Parser) -> Result[Expr, SyntaxError] {
  let stages : Array[Expr] = []
  let first = match self.parse_stage_expr(false) {
    Ok(e) => e
    Err(e) => return Err(e)
  }
  stages.push(first)
  while true {
    if self.current().kind == Pipe {
      let pipe_tok = self.advance()
      self.skip_newlines()
      if self.current().kind == Eof {
        return Err(
          SyntaxError::new(
            InvalidPipe,
            "trailing `|` without a following pipeline stage",
            pipe_tok.span,
          ),
        )
      }
      match self.parse_stage_expr(false) {
        Ok(stage) => stages.push(stage)
        Err(e) => return Err(e)
      }
      continue
    }
    // Allow explicit leading `|` on the next line inside `let x =\n  from a\n  | filter b`.
    if self.current().kind == Newline && self.peek_non_newline().kind == Pipe {
      self.skip_newlines()
      continue
    }
    break
  }
  self.collapse_pipeline(stages)
}

///|
/// Parse a single pipeline stage: either a lambda function definition,
/// a function call `callee arg1 arg2`, or a binary/unary/atomic expression.
fn Parser::parse_stage_expr(
  self : Parser,
  allow_multiline_infix : Bool,
) -> Result[Expr, SyntaxError] {
  match self.enter_depth(self.current().span) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let res = self.parse_stage_expr_inner(allow_multiline_infix)
  self.leave_depth()
  res
}

///|
fn Parser::parse_stage_expr_inner(
  self : Parser,
  allow_multiline_infix : Bool,
) -> Result[Expr, SyntaxError] {
  if self.looks_like_lambda() {
    return self.parse_lambda()
  }
  // If the stage starts with a potentially callable identifier or parenthesized expr,
  // parse the postfix head first so unary call arguments like `sort -salary` and
  // `take -5` are distinguished from binary `a - b` before binary parsing runs.
  let starts_callable = match self.current().kind {
    Ident(_) | QuotedIdent(_) | LParen => true
    _ => false
  }
  if starts_callable {
    let head = match self.parse_postfix_expr() {
      Ok(e) => e
      Err(e) => return Err(e)
    }
    let can_call = match head.kind {
      Ident(_) => self.can_start_call_arg(true)
      Paren(_) =>
        match self.current().kind {
          Minus | Plus => false
          _ => self.can_start_call_arg(true)
        }
      _ => false
    }
    if can_call {
      return self.parse_func_call_args(head)
    }
    let range_head = match self.parse_range_tail(head) {
      Ok(e) => e
      Err(e) => return Err(e)
    }
    return self.parse_binary_tail(range_head, 1, false, allow_multiline_infix)
  }
  self.parse_binary_expr(1, false, allow_multiline_infix)
}

///|
/// Look ahead without mutating parser state to determine if the current position
/// begins a PRQL lambda / function declaration (`[func] params... -> body`).
fn Parser::looks_like_lambda(self : Parser) -> Bool {
  let mut i = 0
  if self.peek(i).kind == Ident("func") {
    i += 1
  }
  if self.peek(i).kind == Arrow {
    return true
  }
  let mut saw_param = false
  while true {
    let tok = self.peek(i)
    match tok.kind {
      Arrow => return saw_param
      Ident(_) | QuotedIdent(_) => {
        saw_param = true
        i += 1
        // Optional type annotation `<...>`
        if self.peek(i).kind == Lt {
          match self.scan_type_annotation(i) {
            Some(next_i) => i = next_i
            None => return false
          }
        }
        // Optional default value `:expr`
        if self.peek(i).kind == Colon {
          i += 1
          match self.scan_default_param_value(i, true) {
            Some(next_i) => i = next_i
            None => return false
          }
          // Optional type annotation after default value
          if self.peek(i).kind == Lt {
            match self.scan_type_annotation(i) {
              Some(next_i) => i = next_i
              None => return false
            }
          }
        }
      }
      _ => return false
    }
  }
  false
}

///|
fn Parser::scan_type_annotation(self : Parser, start : Int32) -> Int32? {
  if self.peek(start).kind != Lt {
    return None
  }
  let mut i = start + 1
  let mut angle_depth = 1
  let mut brace_depth = 0
  let mut bracket_depth = 0
  while angle_depth > 0 {
    match self.peek(i).kind {
      Lt => {
        angle_depth += 1
        i += 1
      }
      Gt => {
        angle_depth -= 1
        i += 1
      }
      LBrace => {
        brace_depth += 1
        i += 1
      }
      RBrace => {
        if brace_depth == 0 {
          return None
        }
        brace_depth -= 1
        i += 1
      }
      LBracket => {
        bracket_depth += 1
        i += 1
      }
      RBracket => {
        if bracket_depth == 0 {
          return None
        }
        bracket_depth -= 1
        i += 1
      }
      Ident(_)
      | QuotedIdent(_)
      | Dot
      | Comma
      | Assign
      | Range
      | Arrow
      | Pipe
      | LParen
      | RParen
      | Star => i += 1
      _ => return None
    }
  }
  if i == start + 2 || brace_depth != 0 || bracket_depth != 0 {
    None
  } else {
    Some(i)
  }
}

///|
fn Parser::scan_default_param_value(
  self : Parser,
  start : Int32,
  allow_range : Bool,
) -> Int32? {
  let mut i = start
  // Optional prefix unary operator(s)
  while true {
    match self.peek(i).kind {
      Minus | Plus | Bang => i += 1
      _ => break
    }
  }
  match self.peek(i).kind {
    Ident(_)
    | QuotedIdent(_)
    | Int(_)
    | Float(_)
    | StringLit(_)
    | RawStringLit(_)
    | FStringLit(_)
    | SStringLit(_)
    | DateLit(_)
    | TimeLit(_)
    | TimestampLit(_)
    | IntervalLit(_, _)
    | True
    | False
    | Null
    | Param(_) => {
      i += 1
      while self.peek(i).kind == Dot {
        i += 1
        match self.peek(i).kind {
          Ident(_) | QuotedIdent(_) | Star => i += 1
          _ => return None
        }
      }
      // Allow range default like `rows:-2..0` or `rows:0..` (at most one `..`)
      if allow_range && self.peek(i).kind == Range {
        let range_tok = self.peek(i)
        i += 1
        if !range_tok.space_after {
          match self.scan_default_param_value(i, false) {
            Some(next_i) => i = next_i
            None => ()
          }
        }
      }
      Some(i)
    }
    Range if allow_range => {
      let range_tok = self.peek(i)
      i += 1
      if !range_tok.space_after {
        match self.scan_default_param_value(i, false) {
          Some(next_i) => i = next_i
          None => ()
        }
      }
      Some(i)
    }
    LParen | LBrace | LBracket => {
      let mut depth = 0
      while true {
        match self.peek(i).kind {
          LParen | LBrace | LBracket => {
            depth += 1
            i += 1
          }
          RParen | RBrace | RBracket => {
            depth -= 1
            i += 1
            if depth == 0 {
              return Some(i)
            }
          }
          Eof => return None
          _ => i += 1
        }
      }
      None
    }
    _ => None
  }
}

///|
fn Parser::parse_type_annotation(self : Parser) -> Result[String, SyntaxError] {
  let start_tok = match self.expect(Lt) {
    Ok(t) => t
    Err(e) => return Err(e)
  }
  if self.current().kind == Gt {
    let end_tok = self.advance()
    return Err(
      SyntaxError::new(
        InvalidFunctionParam,
        "empty type annotation `<>`",
        start_tok.span.merge(end_tok.span),
      ),
    )
  }
  let ty_expr = match self.parse_type_expr() {
    Ok(t) => t
    Err(e) =>
      match e.code {
        ParseDepthExceeded | TooManyAstNodes => return Err(e)
        _ =>
          return Err(SyntaxError::new(InvalidFunctionParam, e.message, e.span))
      }
  }
  if self.current().kind != Gt {
    let tok = self.current()
    return Err(
      SyntaxError::new(
        InvalidFunctionParam,
        "expected `>` to close type annotation, found \{tok.kind.describe()}",
        tok.span,
      ),
    )
  }
  let _ = self.advance() // consume '>'
  Ok(format_type_expr(ty_expr))
}

///|
fn Parser::parse_lambda(self : Parser) -> Result[Expr, SyntaxError] {
  let start_span = self.current().span
  if self.current().kind == Ident("func") {
    let _ = self.advance()
  }
  let positional_params : Array[FuncParam] = []
  let named_params : Array[FuncParam] = []
  while self.current().kind != Arrow && self.current().kind != Eof {
    let p_tok = self.current()
    let name = match token_ident_name(p_tok.kind) {
      Some(n) => {
        let _ = self.advance()
        n
      }
      None =>
        return Err(
          SyntaxError::new(
            InvalidFunctionParam,
            "expected function parameter name, found \{p_tok.kind.describe()}",
            p_tok.span,
          ),
        )
    }
    let mut end_span = p_tok.span
    let mut ty : String? = None
    if self.current().kind == Lt {
      match self.parse_type_annotation() {
        Ok(t) => {
          ty = Some(t)
          end_span = self.peek(-1).span
        }
        Err(e) => return Err(e)
      }
    }
    let mut default_value : Expr? = None
    if self.current().kind == Colon {
      let _ = self.advance()
      match self.parse_range_expr(true) {
        Ok(dv) => {
          end_span = dv.span
          default_value = Some(dv)
        }
        Err(e) => return Err(e)
      }
      if self.current().kind == Lt && ty is None {
        match self.parse_type_annotation() {
          Ok(t) => {
            ty = Some(t)
            end_span = self.peek(-1).span
          }
          Err(e) => return Err(e)
        }
      }
    }
    let param : FuncParam = {
      name,
      ty,
      default_value,
      span: p_tok.span.merge(end_span),
    }
    match default_value {
      Some(_) => named_params.push(param)
      None => positional_params.push(param)
    }
  }
  match self.expect(Arrow) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let return_ty = if self.current().kind == Lt {
    match self.parse_type_annotation() {
      Ok(t) => Some(t)
      Err(e) => return Err(e)
    }
  } else {
    None
  }
  if self.current().kind == Newline {
    self.skip_newlines()
  }
  let body = match self.parse_inline_pipeline() {
    Ok(b) => b
    Err(e) => return Err(e)
  }
  self.make_expr(
    Func(positional_params, named_params, return_ty, body),
    start_span.merge(body.span),
  )
}

///|
fn is_arg_terminator(kind : TokenKind) -> Bool {
  match kind {
    Newline | Pipe | RParen | RBrace | RBracket | Comma | Eof => true
    _ => false
  }
}

///|
fn Parser::can_start_call_arg(self : Parser, first_arg : Bool) -> Bool {
  let tok = self.current()
  match tok.kind {
    Ident("in") => false
    Ident(_)
    | QuotedIdent(_)
    | Int(_)
    | Float(_)
    | StringLit(_)
    | RawStringLit(_)
    | FStringLit(_)
    | SStringLit(_)
    | DateLit(_)
    | TimeLit(_)
    | TimestampLit(_)
    | IntervalLit(_, _)
    | Param(_)
    | True
    | False
    | Null
    | LParen
    | LBrace
    | LBracket
    | Bang => true
    Range => tok.space_before
    Star => first_arg && is_arg_terminator(self.peek(1).kind)
    // Unary call argument like `sort -salary`, `take -5`, `sort +age`:
    // requires whitespace before `-`/`+` AND no whitespace after it.
    Minus | Plus => tok.space_before && !tok.space_after
    _ => false
  }
}

///|
fn Parser::parse_func_call_args(
  self : Parser,
  callee : Expr,
) -> Result[Expr, SyntaxError] {
  let args : Array[Expr] = []
  let named_args : Array[NamedArg] = []
  let mut end_span = callee.span
  let mut first = true
  while self.can_start_call_arg(first) {
    first = false
    // Named argument `name:value`
    match token_ident_name(self.current().kind) {
      Some(name) if self.peek(1).kind == Colon => {
        let name_tok = self.advance()
        let _ = self.advance() // ':'
        match self.parse_binary_expr(1, true, false) {
          Ok(val) => {
            let arg_span = name_tok.span.merge(val.span)
            end_span = arg_span
            named_args.push({ name, value: val, span: arg_span, })
            continue
          }
          Err(e) => return Err(e)
        }
      }
      // Assigned argument `alias = expr` (e.g. `from e=employees`, `join d=departments (==id)`)
      Some(alias_name) if self.peek(1).kind == Assign => {
        let name_tok = self.advance()
        let _ = self.advance() // '='
        match self.parse_binary_expr(1, true, false) {
          Ok(val) => {
            let assign_span = name_tok.span.merge(val.span)
            end_span = assign_span
            match self.make_expr(Assign(alias_name, val), assign_span) {
              Ok(assign_expr) => {
                args.push(assign_expr)
                continue
              }
              Err(e) => return Err(e)
            }
          }
          Err(e) => return Err(e)
        }
      }
      _ => ()
    }
    match self.parse_binary_expr(1, true, false) {
      Ok(arg) => {
        end_span = arg.span
        args.push(arg)
      }
      Err(e) => return Err(e)
    }
  }
  self.make_expr(
    FuncCall(callee, args, named_args),
    callee.span.merge(end_span),
  )
}

///|
fn token_to_binary_op(tok : Token, in_call_arg : Bool) -> BinaryOp? {
  match tok.kind {
    Or => Some(Or)
    And => Some(And)
    Coalesce => Some(Coalesce)
    Eq => Some(Eq)
    Ne => Some(Ne)
    RegexSearch => Some(RegexSearch)
    Lt => Some(Lt)
    Lte => Some(Lte)
    Gt => Some(Gt)
    Gte => Some(Gte)
    Ident("in") => Some(In)
    Plus =>
      if in_call_arg && tok.space_before && !tok.space_after {
        None
      } else {
        Some(Add)
      }
    Minus =>
      if in_call_arg && tok.space_before && !tok.space_after {
        None
      } else {
        Some(Sub)
      }
    Star => Some(Mul)
    Slash => Some(DivFloat)
    DoubleSlash => Some(DivInt)
    Percent => Some(Mod)
    Pow => Some(Pow)
    _ => None
  }
}

///|
/// Pratt binary expression parser covering PRQL precedence levels 1..8
/// (`||`, `&&`, `??`, comparisons + `in`, `+`/`-`, `*`/`/`/`//`/`%`, `**`).
fn Parser::parse_binary_expr(
  self : Parser,
  min_prec : Int32,
  in_call_arg : Bool,
  allow_multiline_infix : Bool,
) -> Result[Expr, SyntaxError] {
  let lhs = match self.parse_range_expr(in_call_arg) {
    Ok(e) => e
    Err(e) => return Err(e)
  }
  self.parse_binary_tail(lhs, min_prec, in_call_arg, allow_multiline_infix)
}

///|
fn Parser::parse_binary_tail(
  self : Parser,
  initial_lhs : Expr,
  min_prec : Int32,
  in_call_arg : Bool,
  allow_multiline_infix : Bool,
) -> Result[Expr, SyntaxError] {
  let mut lhs = initial_lhs
  let max_depth = self.effective_max_depth()
  let mut chain_steps : Int32 = 0
  while true {
    let op_tok = if allow_multiline_infix && self.current().kind == Newline {
      let next = self.peek_non_newline()
      match token_to_binary_op(next, in_call_arg) {
        Some(op) if op.precedence() >= min_prec => {
          self.skip_newlines()
          self.current()
        }
        _ => break
      }
    } else {
      self.current()
    }
    let op = match token_to_binary_op(op_tok, in_call_arg) {
      Some(o) if o.precedence() >= min_prec => o
      _ => break
    }
    chain_steps += 1
    if self.depth + chain_steps > max_depth {
      return Err(
        SyntaxError::new(
          ParseDepthExceeded,
          "nesting depth exceeds limit of \{max_depth}",
          op_tok.span,
        ),
      )
    }
    let _ = self.advance()
    // Allow line breaks after an explicit binary operator (e.g. `a &&\n b`).
    if self.current().kind == Newline {
      self.skip_newlines()
    }
    let next_min_prec = if op == Pow {
      op.precedence()
    } else {
      op.precedence() + 1
    }
    // Right-associative `**` recurses at the same precedence level and must
    // consume parser depth budget just like parenthesized nesting.
    let rhs = if op == Pow {
      match self.enter_depth(op_tok.span) {
        Ok(_) => ()
        Err(e) => return Err(e)
      }
      let rhs_res = self.parse_binary_expr(
        next_min_prec, in_call_arg, allow_multiline_infix,
      )
      self.leave_depth()
      match rhs_res {
        Ok(e) => e
        Err(e) => return Err(e)
      }
    } else {
      match
        self.parse_binary_expr(
          next_min_prec, in_call_arg, allow_multiline_infix,
        ) {
        Ok(e) => e
        Err(e) => return Err(e)
      }
    }
    let span = lhs.span.merge(rhs.span)
    lhs = match self.make_expr(Binary(op, lhs, rhs), span) {
      Ok(e) => e
      Err(e) => return Err(e)
    }
  }
  Ok(lhs)
}

///|
fn Parser::can_start_range_bound(self : Parser) -> Bool {
  match self.current().kind {
    Ident(_)
    | QuotedIdent(_)
    | Int(_)
    | Float(_)
    | StringLit(_)
    | RawStringLit(_)
    | FStringLit(_)
    | SStringLit(_)
    | DateLit(_)
    | TimeLit(_)
    | TimestampLit(_)
    | IntervalLit(_, _)
    | Param(_)
    | True
    | False
    | Null
    | LParen
    | Minus
    | Plus => true
    _ => false
  }
}

///|
/// Parse range expressions (`a..b`, `..b`, `a..`, `..`) above unary/postfix expressions.
fn Parser::parse_range_expr(
  self : Parser,
  in_call_arg : Bool,
) -> Result[Expr, SyntaxError] {
  let _ = in_call_arg
  if self.current().kind == Range {
    let range_tok = self.advance()
    if !range_tok.space_after && self.can_start_range_bound() {
      let rhs = match self.parse_unary_expr() {
        Ok(e) => e
        Err(e) => return Err(e)
      }
      return self.make_expr(
        Range(None, Some(rhs)),
        range_tok.span.merge(rhs.span),
      )
    }
    return self.make_expr(Range(None, None), range_tok.span)
  }
  let lhs = match self.parse_unary_expr() {
    Ok(e) => e
    Err(e) => return Err(e)
  }
  self.parse_range_tail(lhs)
}

///|
fn Parser::parse_range_tail(
  self : Parser,
  lhs : Expr,
) -> Result[Expr, SyntaxError] {
  if self.current().kind == Range {
    let range_tok = self.advance()
    if !range_tok.space_after && self.can_start_range_bound() {
      let rhs = match self.parse_unary_expr() {
        Ok(e) => e
        Err(e) => return Err(e)
      }
      return self.make_expr(
        Range(Some(lhs), Some(rhs)),
        lhs.span.merge(rhs.span),
      )
    }
    return self.make_expr(
      Range(Some(lhs), None),
      lhs.span.merge(range_tok.span),
    )
  }
  Ok(lhs)
}

///|
fn Parser::parse_unary_expr(self : Parser) -> Result[Expr, SyntaxError] {
  let tok = self.current()
  let op : UnaryOp? = match tok.kind {
    Minus => Some(Neg)
    Plus => Some(Pos)
    Bang => Some(Not)
    Eq => Some(EqSelf)
    _ => None
  }
  match op {
    Some(unary_op) => {
      let _ = self.advance()
      match self.enter_depth(tok.span) {
        Ok(_) => ()
        Err(e) => return Err(e)
      }
      let operand_res = self.parse_unary_expr()
      self.leave_depth()
      match operand_res {
        Ok(operand) =>
          self.make_expr(Unary(unary_op, operand), tok.span.merge(operand.span))
        Err(e) => Err(e)
      }
    }
    None => self.parse_postfix_expr()
  }
}

///|
fn Parser::parse_postfix_expr(self : Parser) -> Result[Expr, SyntaxError] {
  let mut expr = match self.parse_atom() {
    Ok(e) => e
    Err(e) => return Err(e)
  }
  while self.current().kind == Dot {
    let dot_tok = self.advance()
    let seg_tok = self.current()
    let seg_name = match seg_tok.kind {
      Ident(s) => {
        let _ = self.advance()
        s
      }
      QuotedIdent(s) => {
        let _ = self.advance()
        s
      }
      Star => {
        let _ = self.advance()
        "*"
      }
      _ =>
        return Err(
          SyntaxError::new(
            ExpectedToken,
            "expected field name or `*` after `.`, found \{seg_tok.kind.describe()}",
            dot_tok.span.merge(seg_tok.span),
          ),
        )
    }
    let span = expr.span.merge(seg_tok.span)
    match expr.kind {
      Ident(parts) => {
        let next_parts = parts.copy()
        next_parts.push(seg_name)
        expr = match self.make_expr(Ident(next_parts), span) {
          Ok(e) => e
          Err(e) => return Err(e)
        }
      }
      _ =>
        return Err(
          SyntaxError::new(
            UnexpectedToken,
            "member access `.` is only allowed on identifiers and paths",
            span,
          ),
        )
    }
  }
  Ok(expr)
}

///|
fn Parser::parse_interpolated_parts(
  self : Parser,
  raw_parts : Array[RawInterpolatePart],
  outer_span : Span,
) -> Result[Array[InterpolateItem], SyntaxError] {
  let items : Array[InterpolateItem] = []
  for part in raw_parts {
    match part {
      Literal(s) => items.push(Literal(s))
      Expr(expr_src, base_offset, fmt_spec) => {
        if expr_src.trim().is_empty() {
          return Err(
            SyntaxError::new(
              UnterminatedInterpolation,
              "empty `{}` interpolation inside string literal",
              outer_span,
            ),
          )
        }
        let (sub_lex, next_token_count) = match
          lex_at_offset_with_budget(
            expr_src,
            self.limits,
            base_offset,
            self.token_count,
          ) {
          Ok(r) => r
          Err(e) => return Err(e)
        }
        self.token_count = next_token_count
        let sub_parser : Parser = {
          tokens: sub_lex.tokens,
          limits: self.limits,
          pos: 0,
          depth: self.depth + 1,
          node_count: self.node_count,
          token_count: self.token_count,
        }
        let max_depth = self.effective_max_depth()
        if sub_parser.depth > max_depth {
          return Err(
            SyntaxError::new(
              ParseDepthExceeded,
              "nesting depth exceeds limit of \{max_depth}",
              outer_span,
            ),
          )
        }
        sub_parser.skip_newlines()
        let inner_expr = match sub_parser.parse_inline_pipeline() {
          Ok(e) => e
          Err(e) => return Err(e)
        }
        sub_parser.skip_newlines()
        if sub_parser.current().kind != Eof {
          let bad = sub_parser.current()
          return Err(
            SyntaxError::new(
              UnexpectedToken,
              "unexpected \{bad.kind.describe()} in interpolated expression",
              bad.span,
            ),
          )
        }
        self.node_count = sub_parser.node_count
        self.token_count = sub_parser.token_count
        items.push(Expr(inner_expr, fmt_spec))
      }
    }
  }
  Ok(items)
}

///|
fn Parser::parse_atom(self : Parser) -> Result[Expr, SyntaxError] {
  let tok = self.current()
  match tok.kind {
    Ident("case") if self.peek(1).kind == LBracket => self.parse_case()
    Ident(s) => {
      let _ = self.advance()
      self.make_expr(Ident([s]), tok.span)
    }
    QuotedIdent(s) => {
      let _ = self.advance()
      self.make_expr(Ident([s]), tok.span)
    }
    Star => {
      let _ = self.advance()
      self.make_expr(Ident(["*"]), tok.span)
    }
    Null => {
      let _ = self.advance()
      self.make_expr(Literal(Null), tok.span)
    }
    True => {
      let _ = self.advance()
      self.make_expr(Literal(Bool(true)), tok.span)
    }
    False => {
      let _ = self.advance()
      self.make_expr(Literal(Bool(false)), tok.span)
    }
    Int(s) => {
      let _ = self.advance()
      self.make_expr(Literal(Int(s)), tok.span)
    }
    Float(s) => {
      let _ = self.advance()
      self.make_expr(Literal(Float(s)), tok.span)
    }
    StringLit(s) => {
      let _ = self.advance()
      self.make_expr(Literal(String(s)), tok.span)
    }
    RawStringLit(s) => {
      let _ = self.advance()
      self.make_expr(Literal(RawString(s)), tok.span)
    }
    DateLit(s) => {
      let _ = self.advance()
      self.make_expr(Literal(Date(s)), tok.span)
    }
    TimeLit(s) => {
      let _ = self.advance()
      self.make_expr(Literal(Time(s)), tok.span)
    }
    TimestampLit(s) => {
      let _ = self.advance()
      self.make_expr(Literal(Timestamp(s)), tok.span)
    }
    IntervalLit(v, u) => {
      let _ = self.advance()
      self.make_expr(Literal(ValueAndUnit(v, u)), tok.span)
    }
    Param(p) => {
      let _ = self.advance()
      self.make_expr(Param(p), tok.span)
    }
    FStringLit(parts) => {
      let _ = self.advance()
      match self.parse_interpolated_parts(parts, tok.span) {
        Ok(items) => self.make_expr(FString(items), tok.span)
        Err(e) => Err(e)
      }
    }
    SStringLit(parts) => {
      let _ = self.advance()
      match self.parse_interpolated_parts(parts, tok.span) {
        Ok(items) => self.make_expr(SString(items), tok.span)
        Err(e) => Err(e)
      }
    }
    LParen => self.parse_paren()
    LBrace => self.parse_tuple()
    LBracket => self.parse_array()
    _ =>
      Err(
        SyntaxError::new(
          UnexpectedToken,
          "expected expression, found \{tok.kind.describe()}",
          tok.span,
        ),
      )
  }
}

///|
fn Parser::parse_paren(self : Parser) -> Result[Expr, SyntaxError] {
  let open_tok = self.advance()
  match self.enter_depth(open_tok.span) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let inner_res = self.parse_paren_inner(open_tok.span)
  self.leave_depth()
  inner_res
}

///|
fn Parser::parse_paren_inner(
  self : Parser,
  open_span : Span,
) -> Result[Expr, SyntaxError] {
  self.skip_newlines()
  if self.current().kind == RParen {
    let close_tok = self.advance()
    return Err(
      SyntaxError::new(
        UnexpectedToken,
        "empty parenthesized expression `()` is not allowed",
        open_span.merge(close_tok.span),
      ),
    )
  }
  let stages : Array[Expr] = []
  let first = match self.parse_stage_expr(true) {
    Ok(e) => e
    Err(e) => return Err(e)
  }
  stages.push(first)
  while true {
    if self.current().kind == Pipe {
      let pipe_tok = self.advance()
      self.skip_newlines()
      if self.current().kind == RParen || self.current().kind == Eof {
        return Err(
          SyntaxError::new(
            InvalidPipe,
            "trailing `|` inside parentheses",
            pipe_tok.span,
          ),
        )
      }
      match self.parse_stage_expr(true) {
        Ok(stage) => stages.push(stage)
        Err(e) => return Err(e)
      }
      continue
    }
    if self.current().kind == Newline {
      self.skip_newlines()
      if self.current().kind == RParen || self.current().kind == Eof {
        break
      }
      if self.current().kind == Pipe {
        continue
      }
      match self.parse_stage_expr(true) {
        Ok(stage) => stages.push(stage)
        Err(e) => return Err(e)
      }
      continue
    }
    break
  }
  let close_tok = match self.expect(RParen) {
    Ok(t) => t
    Err(e) => return Err(e)
  }
  let inner = match self.collapse_pipeline(stages) {
    Ok(e) => e
    Err(e) => return Err(e)
  }
  self.make_expr(Paren(inner), open_span.merge(close_tok.span))
}

///|
fn Parser::parse_tuple_item(self : Parser) -> Result[Expr, SyntaxError] {
  match token_ident_name(self.current().kind) {
    Some(alias_name) if self.peek(1).kind == Assign => {
      let name_tok = self.advance()
      let _ = self.advance() // '='
      if self.current().kind == Newline {
        self.skip_newlines()
      }
      match self.parse_inline_pipeline() {
        Ok(val) =>
          self.make_expr(Assign(alias_name, val), name_tok.span.merge(val.span))
        Err(e) => Err(e)
      }
    }
    _ => self.parse_inline_pipeline()
  }
}

///|
fn Parser::parse_tuple(self : Parser) -> Result[Expr, SyntaxError] {
  let open_tok = self.advance()
  match self.enter_depth(open_tok.span) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let res = self.parse_tuple_inner(open_tok.span)
  self.leave_depth()
  res
}

///|
fn Parser::parse_tuple_inner(
  self : Parser,
  open_span : Span,
) -> Result[Expr, SyntaxError] {
  let items : Array[Expr] = []
  self.skip_newlines()
  while self.current().kind != RBrace && self.current().kind != Eof {
    match self.parse_tuple_item() {
      Ok(item) => items.push(item)
      Err(e) => return Err(e)
    }
    if self.current().kind == Comma {
      let _ = self.advance()
      self.skip_newlines()
    } else if self.current().kind == Newline {
      self.skip_newlines()
    } else {
      break
    }
  }
  let close_tok = match self.expect(RBrace) {
    Ok(t) => t
    Err(e) => return Err(e)
  }
  self.make_expr(Tuple(items), open_span.merge(close_tok.span))
}

///|
fn Parser::parse_array(self : Parser) -> Result[Expr, SyntaxError] {
  let open_tok = self.advance()
  match self.enter_depth(open_tok.span) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let res = self.parse_array_inner(open_tok.span)
  self.leave_depth()
  res
}

///|
fn Parser::parse_array_inner(
  self : Parser,
  open_span : Span,
) -> Result[Expr, SyntaxError] {
  let items : Array[Expr] = []
  self.skip_newlines()
  while self.current().kind != RBracket && self.current().kind != Eof {
    match self.parse_inline_pipeline() {
      Ok(item) => items.push(item)
      Err(e) => return Err(e)
    }
    if self.current().kind == Comma {
      let _ = self.advance()
      self.skip_newlines()
    } else if self.current().kind == Newline {
      self.skip_newlines()
    } else {
      break
    }
  }
  let close_tok = match self.expect(RBracket) {
    Ok(t) => t
    Err(e) => return Err(e)
  }
  self.make_expr(Array(items), open_span.merge(close_tok.span))
}

///|
fn Parser::parse_case(self : Parser) -> Result[Expr, SyntaxError] {
  let case_tok = self.advance() // 'case'
  let _ = self.advance() // '['
  match self.enter_depth(case_tok.span) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  let res = self.parse_case_inner(case_tok.span)
  self.leave_depth()
  res
}

///|
fn Parser::parse_case_inner(
  self : Parser,
  case_span : Span,
) -> Result[Expr, SyntaxError] {
  let branches : Array[CaseBranch] = []
  self.skip_newlines()
  while self.current().kind != RBracket && self.current().kind != Eof {
    let cond = match self.parse_inline_pipeline() {
      Ok(c) => c
      Err(e) => return Err(e)
    }
    if self.current().kind != FatArrow {
      let tok = self.current()
      return Err(
        SyntaxError::new(
          InvalidCaseBranch,
          "expected `=>` in `case` branch, found \{tok.kind.describe()}",
          tok.span,
        ),
      )
    }
    let _ = self.advance()
    if self.current().kind == Newline {
      self.skip_newlines()
    }
    let val = match self.parse_inline_pipeline() {
      Ok(v) => v
      Err(e) => return Err(e)
    }
    branches.push({
      condition: cond,
      value: val,
      span: cond.span.merge(val.span),
    })
    if self.current().kind == Comma {
      let _ = self.advance()
      self.skip_newlines()
    } else if self.current().kind == Newline {
      self.skip_newlines()
    } else {
      break
    }
  }
  let close_tok = match self.expect(RBracket) {
    Ok(t) => t
    Err(e) => return Err(e)
  }
  if branches.is_empty() {
    return Err(
      SyntaxError::new(
        InvalidCaseBranch,
        "`case` expression must contain at least one branch",
        case_span.merge(close_tok.span),
      ),
    )
  }
  self.make_expr(Case(branches), case_span.merge(close_tok.span))
}

///|
/// Parse PRQL source text into a PL AST using default safety limits.
pub fn parse(source : String) -> Result[Program, SyntaxError] {
  parse_with_limits(source, ParseLimits::default())
}

///|
/// Parse PRQL source text into a PL AST using explicit safety limits.
pub fn parse_with_limits(
  source : String,
  limits : ParseLimits,
) -> Result[Program, SyntaxError] {
  let (lexed, used_tokens) = match
    lex_at_offset_with_budget(source, limits, 0, 0) {
    Ok(r) => r
    Err(e) => return Err(e)
  }
  let parser = Parser::new(
    lexed.tokens,
    limits,
    initial_token_count=used_tokens,
  )
  parser.parse_program(lexed.comments)
}
