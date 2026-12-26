///|
test "wb: std builtin metadata lookup covers short, unprefixed, and full std paths" {
  // Aggregates
  guard lookup_builtin(["count"]) is Some(c_spec) else {
    fail("expected count spec")
  }
  assert_eq(c_spec.canonical, "std.count")
  assert_eq(c_spec.kind, Aggregate)
  assert_eq(c_spec.frameable, true)
  assert_eq(c_spec.accepts_relation_placeholder, true)
  assert_eq(lookup_builtin(["std", "count"]), Some(c_spec))

  // Non-frameable vs frameable window functions
  guard lookup_builtin(["lag"]) is Some(lag_spec) else {
    fail("expected lag spec")
  }
  assert_eq(lag_spec.kind, Window)
  assert_eq(lag_spec.frameable, false)
  guard lookup_builtin(["first"]) is Some(first_spec) else {
    fail("expected first spec")
  }
  assert_eq(first_spec.kind, Window)
  assert_eq(first_spec.frameable, true)

  // Prefix-free submodule paths
  guard lookup_builtin(["text", "lower"]) is Some(tl) else {
    fail("expected text.lower")
  }
  assert_eq(tl.canonical, "std.text.lower")
  assert_eq(lookup_builtin(["std", "text", "lower"]), Some(tl))
  guard lookup_builtin(["math", "round"]) is Some(mr) else {
    fail("expected math.round")
  }
  assert_eq(mr.min_args, 1)
  assert_eq(mr.max_args, Some(2))
  guard lookup_builtin(["date", "to_text"]) is Some(dt) else {
    fail("expected date.to_text")
  }
  assert_eq(dt.canonical, "std.date.to_text")
  assert_eq(lookup_builtin(["unknown_fn"]), None)
  assert_true(is_cast_ident(["as"]))
  assert_true(is_cast_ident(["std", "as"]))
  assert_true(!is_cast_ident(["cast"]))
}

///|
test "wb: Frame lookup, disambiguation, upsert_derived, and exclude invariants" {
  let frame = Frame::empty()
  frame.columns.push(All(Some("e"), 0, 0, 0))
  frame.columns.push(Single(Some("bonus"), 1, None))

  // Explicit Single wins over All wildcard
  guard frame.lookup_unqualified("bonus") is FoundSingle(1, Some("bonus"), None) else {
    fail("expected FoundSingle for bonus")
  }
  // Unknown column falls back to single All wildcard
  guard frame.lookup_unqualified("salary") is FoundWildcard(0, 0, 0, Some("e")) else {
    fail("expected FoundWildcard for salary")
  }

  // Adding a second All makes unqualified unknown lookup Ambiguous, while Single still wins
  frame.columns.push(All(Some("d"), 1, 1, 2))
  guard frame.lookup_unqualified("bonus") is FoundSingle(1, Some("bonus"), None) else {
    fail("expected Single bonus to still win over two wildcards")
  }
  guard frame.lookup_unqualified("salary") is Ambiguous(_) else {
    fail("expected Ambiguous across two All wildcards")
  }
  guard frame.lookup_qualified("d", "name") is FoundWildcard(1, 1, 2, Some("d")) else {
    fail("expected FoundWildcard for d.name")
  }

  // upsert_derived replaces Single in-place without duplicating
  frame.upsert_derived(Some("bonus"), 9)
  assert_eq(frame.columns.length(), 3)
  assert_eq(frame.columns[1], Single(Some("bonus"), 9, None))

  // exclude_unqualified refuses unknown wildcard column and removes explicit Single
  guard frame.exclude_unqualified("salary") is UnknownWildcardColumn("salary") else {
    fail("expected UnknownWildcardColumn for salary")
  }
  guard frame.exclude_unqualified("bonus") is Removed else {
    fail("expected Removed for bonus")
  }
  guard frame.exclude_alias_wildcard("d") is Removed else {
    fail("expected Removed for d.*")
  }
  assert_eq(frame.columns, [All(Some("e"), 0, 0, 0)])
}

///|
test "wb: @rq.parse_uint64_literal, @rq.eval_const_int64, and make_signed_int_expr handle all radices and Int64::MIN" {
  let z = @syntax.Span::empty(0)
  assert_eq(@rq.parse_uint64_literal("42"), Some(42L))
  assert_eq(@rq.parse_uint64_literal("1_000_000"), Some(1000000L))
  assert_eq(@rq.parse_uint64_literal("0xFF"), Some(255L))
  assert_eq(@rq.parse_uint64_literal("0XFF"), Some(255L))
  assert_eq(@rq.parse_uint64_literal("0b1010"), Some(10L))
  assert_eq(@rq.parse_uint64_literal("0B1010"), Some(10L))
  assert_eq(@rq.parse_uint64_literal("0o755"), Some(493L))
  assert_eq(@rq.parse_uint64_literal("0O755"), Some(493L))
  assert_eq(
    @rq.parse_uint64_literal("9223372036854775807"),
    Some(9223372036854775807L),
  )
  assert_eq(@rq.parse_uint64_literal("9223372036854775808"), None)
  assert_eq(@rq.parse_uint64_literal("0x8000000000000000"), None)
  assert_eq(@rq.parse_uint64_literal("18446744073709551617"), None)
  assert_eq(@rq.parse_uint64_literal(""), None)
  assert_eq(@rq.parse_uint64_literal("0x"), None)
  assert_eq(@rq.parse_uint64_literal("12z"), None)
  // Full-radix Int64::MIN, leading zeros, underscores, and off-by-one overflows
  let neg = fn(raw : String) -> @rq.Expr {
    { kind: Unary(Neg, { kind: Literal(Int(raw)), span: z, }), span: z, }
  }
  let min_i64 : Int64 = -9223372036854775808L
  assert_eq(@rq.eval_const_int64(neg("9223372036854775808")), Some(min_i64))
  assert_eq(@rq.eval_const_int64(neg("0009223372036854775808")), Some(min_i64))
  assert_eq(@rq.eval_const_int64(neg("0x8000_0000_0000_0000")), Some(min_i64))
  assert_eq(@rq.eval_const_int64(neg("0X8000000000000000")), Some(min_i64))
  assert_eq(
    @rq.eval_const_int64(neg("0o1000000000000000000000")),
    Some(min_i64),
  )
  assert_eq(
    @rq.eval_const_int64(
      neg("0b1000000000000000000000000000000000000000000000000000000000000000"),
    ),
    Some(min_i64),
  )
  assert_eq(@rq.eval_const_int64(neg("9223372036854775809")), None)
  assert_eq(@rq.eval_const_int64(neg("0x8000000000000001")), None)
  assert_eq(@rq.eval_const_int64(neg("0o1000000000000000000001")), None)
  // Negating MIN back to positive overflows and must return None
  assert_eq(
    @rq.eval_const_int64({
      kind: Unary(Neg, neg("9223372036854775808")),
      span: z,
    }),
    None,
  )
  // make_signed_int_expr(Int64::MIN) must produce valid unsigned magnitude without overflow
  let min_expr = make_signed_int_expr(min_i64, z)
  assert_eq(@rq.eval_const_int64(min_expr), Some(min_i64))
}

///|
test "wb: SemanticError::to_json escapes control characters and quotes cleanly" {
  let err = SemanticError::new(
    InvalidArgument,
    "bad \"col\"\n\t\u{0001}",
    @syntax.Span::new(0, 3),
    hint="use `id`",
  )
  let json = err.to_json()
  assert_true(json.contains("\"code\":\"invalid_argument\""))
  assert_true(json.contains("\\\"col\\\"\\n\\t\\u0001"))
  assert_true(json.contains("\"hint\":\"use `id`\""))
}

///|
test "wb: validate_produced_rq_expr_depth charges literal-only SString and FString fragments at and over budget" {
  let z = @syntax.Span::empty(0)
  // 1 root step + 499,999 literal fragments = 500,000 exact budget -> Ok
  let at_limit_parts : Array[@rq.InterpolatePart] = Array::make(
    HARD_MAX_TRAVERSAL_STEPS - 1,
    @rq.InterpolatePart::Literal("a"),
  )
  let over_limit_parts : Array[@rq.InterpolatePart] = Array::make(
    HARD_MAX_TRAVERSAL_STEPS,
    @rq.InterpolatePart::Literal("a"),
  )
  let sstr_ok : @rq.Expr = { kind: SString(at_limit_parts), span: z, }
  let fstr_ok : @rq.Expr = { kind: FString(at_limit_parts), span: z, }
  let sstr_over : @rq.Expr = { kind: SString(over_limit_parts), span: z, }
  let fstr_over : @rq.Expr = { kind: FString(over_limit_parts), span: z, }

  assert_true(validate_produced_rq_expr_depth(sstr_ok, 128, [0]) is Ok(_))
  assert_true(validate_produced_rq_expr_depth(fstr_ok, 128, [0]) is Ok(_))

  guard validate_produced_rq_expr_depth(sstr_over, 128, [0]) is Err(e_s) else {
    fail("expected ExpansionStepsExceeded for over-budget literal SString")
  }
  assert_eq(e_s.code, ExpansionStepsExceeded)
  assert_true(e_s.message.contains("safety budget"))

  guard validate_produced_rq_expr_depth(fstr_over, 128, [0]) is Err(e_f) else {
    fail("expected ExpansionStepsExceeded for over-budget literal FString")
  }
  assert_eq(e_f.code, ExpansionStepsExceeded)
  assert_true(e_f.message.contains("safety budget"))
}

///|
fn wb_make_resolver(
  entries : Array[(Array[String], Array[String])],
) -> Resolver {
  let limits = @rq.CompileLimits::default()
  let schema : Map[String, Array[String]] = Map([])
  for pair in entries {
    schema.set(schema_path_key(pair.0), pair.1)
  }
  Resolver::new_with_schema_map(limits, SemanticPolicy::default(), schema)
}

///|
fn wb_resolve_state(resolver : Resolver, source : String) -> PipelineState {
  let limits = @rq.CompileLimits::default()
  let program = match @syntax.parse_with_limits(source, limits.parse) {
    Ok(p) => p
    Err(_) => abort("wb parse failed for source")
  }
  let expr = match program.stmts[0].kind {
    Query(e) => e
    _ => abort("wb expected query statement")
  }
  let ctx : EvalCtx = {
    env: Env::new(None),
    active_calls: [],
    active_vars: [],
  }
  match resolver.resolve_pipeline_state(expr, ctx, None) {
    Ok(s) => s
    Err(e) => abort("wb resolve failed: " + e.render(source))
  }
}

///|
fn wb_slot_cids(slots : Array[SourceSlot]) -> Array[Int32] {
  let out : Array[Int32] = []
  for slot in slots {
    match slot {
      SourceField(_, cid, _, _) => out.push(cid)
      SourceWildcard(wc, _, _) => out.push(wc)
    }
  }
  out
}

///|
fn wb_frame_cids(frame : Frame) -> Array[Int32] {
  let out : Array[Int32] = []
  for col in frame.columns {
    match col {
      Single(_, cid, _) => out.push(cid)
      All(_, _, _, wc) => out.push(wc)
    }
  }
  out
}

///|
fn wb_alias_frame(frame : Frame, alias_name : String) -> Frame {
  let out = Frame::empty()
  for col in frame.columns {
    match col {
      Single(n, cid, _) => out.columns.push(Single(n, cid, Some(alias_name)))
      All(_, tid, tref, wc) =>
        out.columns.push(All(Some(alias_name), tid, tref, wc))
    }
  }
  out
}

///|
test "wb: Round 5B bind_current_relation_as_alias expands [0,3,2,4] with structural identity isolation" {
  let resolver = wb_make_resolver([
    (["t"], ["id", "amount", "dept"]),
    (["u"], ["k", "amount"]),
  ])
  let state = wb_resolve_state(
    resolver, "from t\nderive {amount = amount * 2, extra = amount + 5}\n",
  )
  assert_eq(wb_frame_cids(state.frame), [0, 3, 2, 4])
  assert_eq(state.scope.qualifiers.length(), 1)
  let t_binding = state.scope.qualifiers[0]
  assert_eq(t_binding.alias_name, Some("t"))
  assert_eq(wb_slot_cids(t_binding.original), [0, 1, 2])
  assert_eq(t_binding.allowed, [0, 1, 2])
  let t_qid = t_binding.id
  let trefs_before = resolver.next_table_ref_id
  let tables_before = resolver.tables.length()
  let (w_scope, w_qid) = resolver.bind_current_relation_as_alias(
    "w",
    state.frame.columns,
  )
  assert_eq(resolver.next_table_ref_id, trefs_before)
  assert_eq(resolver.tables.length(), tables_before)
  assert_true(w_qid != t_qid)
  assert_eq(w_scope.qualifiers.length(), 1)
  let w_b = w_scope.qualifiers[0]
  assert_true(w_b.id == w_qid)
  assert_eq(w_b.alias_name, Some("w"))
  assert_eq(wb_slot_cids(w_b.original), [0, 3, 2, 4])
  assert_eq(w_b.allowed, [0, 1, 2, 3])
  // Per-slot physical origin: physical columns keep t/tref0; computed columns
  // carry no invented single physical origin (-1, -1).
  match w_b.original[0] {
    SourceField(_, 0, tid, tref) => {
      assert_eq(tid, 0)
      assert_eq(tref, 0)
    }
    _ => fail("expected physical source slot for id")
  }
  match w_b.original[1] {
    SourceField(_, 3, tid, tref) => {
      assert_eq(tid, -1)
      assert_eq(tref, -1)
    }
    _ => fail("expected computed source slot for amount")
  }
  match w_b.original[2] {
    SourceField(_, 2, tid, tref) => {
      assert_eq(tid, 0)
      assert_eq(tref, 0)
    }
    _ => fail("expected physical source slot for dept")
  }
  // The original scope snapshot is untouched by binding a new alias.
  assert_eq(state.scope.qualifiers.length(), 1)
  assert_eq(state.scope.qualifiers[0].allowed, [0, 1, 2])
  assert_eq(wb_slot_cids(state.scope.qualifiers[0].original), [0, 1, 2])
  // Immediately visible ownership covers only columns still carrying alias t;
  // derived output columns are unqualified (`alias = None`) and stay reachable
  // through the newly bound logical view `w` below.
  assert_eq(state.scope.visible.length(), 2)
  // Unified view expands the current output CIDs through the new logical view.
  let alias_frame = wb_alias_frame(state.frame, "w")
  let expanded = resolver.effective_qualified_columns(alias_frame, w_scope, "w")
  let expanded_cids : Array[Int32] = []
  let expanded_names : Array[String?] = []
  for col in expanded {
    match col {
      Single(name, cid, alias_opt) => {
        expanded_names.push(name)
        expanded_cids.push(cid)
        assert_eq(alias_opt, Some("w"))
      }
      All(_, _, _, _) => fail("expected closed named slots only")
    }
  }
  assert_eq(expanded_cids, [0, 3, 2, 4])
  assert_eq(expanded_names, [
    Some("id"),
    Some("amount"),
    Some("dept"),
    Some("extra"),
  ])
  guard resolver.lookup_qualified_with_schema(
      alias_frame, w_scope, "w", "amount",
    )
    is FoundSingle(cid_a, _, _) else {
    fail("expected qualified single lookup to succeed")
  }
  assert_eq(cid_a, 3)
  guard resolver.lookup_qualified_with_schema(alias_frame, w_scope, "w", "id")
    is FoundSingle(cid_i, _, _) else {
    fail("expected qualified id lookup to succeed")
  }
  assert_eq(cid_i, 0)
}

///|
test "wb: private QualifierId never enters physical identity fields or overwrites a TableRef binding" {
  let resolver = wb_make_resolver([
    (["t"], ["id", "amount", "dept"]),
    (["u"], ["k", "amount"]),
  ])
  let st_t = wb_resolve_state(resolver, "from t\n")
  assert_eq(st_t.scope.qualifiers.length(), 1)
  let t_qid = st_t.scope.qualifiers[0].id
  assert_eq(t_qid.raw, 0)
  assert_eq(st_t.frame.inputs[0].table_ref_id, 0)
  let (w_scope, w_qid) = resolver.bind_current_relation_as_alias(
    "w",
    st_t.frame.columns,
  )
  assert_eq(w_qid.raw, 1)
  let st_u = wb_resolve_state(resolver, "from u\n")
  assert_eq(st_u.scope.qualifiers.length(), 1)
  let u_binding = st_u.scope.qualifiers[0]
  assert_eq(u_binding.alias_name, Some("u"))
  // Numeric coincidence: w's QualifierId raw value equals u's physical
  // TableRefId (both 1), and u's QualifierId raw (2) is distinct. They are
  // stored in separate domains, so neither overwrites the other.
  assert_eq(w_qid.raw, 1)
  assert_eq(st_u.frame.inputs[0].table_ref_id, 1)
  assert_eq(u_binding.id.raw, 2)
  assert_true(st_u.frame.inputs[0].table_ref_id != u_binding.id.raw)
  // u's own scope and frame only expose u's physical columns [3, 4].
  assert_eq(wb_slot_cids(u_binding.original), [3, 4])
  let u_view = resolver.effective_qualified_columns(st_u.frame, st_u.scope, "u")
  let u_view_cids : Array[Int32] = []
  for col in u_view {
    match col {
      Single(_, cid, Some(a)) => {
        assert_eq(a, "u")
        u_view_cids.push(cid)
      }
      _ => fail("expected named u columns")
    }
  }
  assert_eq(u_view_cids, [3, 4])
  // The earlier logical w binding still expands its own [0, 1, 2] cids after
  // both the physical TableRef allocator and the new u instance advanced.
  let w_frame = wb_alias_frame(st_t.frame, "w")
  let w_view = resolver.effective_qualified_columns(w_frame, w_scope, "w")
  let w_view_cids : Array[Int32] = []
  for col in w_view {
    match col {
      Single(_, cid, Some(a)) if a == "w" => w_view_cids.push(cid)
      _ => fail("expected named w columns")
    }
  }
  assert_eq(w_view_cids, [0, 1, 2])
  // t state snapshot itself still owns exactly one qualifier with all slots.
  assert_eq(st_t.scope.qualifiers.length(), 1)
  assert_true(st_t.scope.qualifiers[0].id == t_qid)
  assert_eq(st_t.scope.qualifiers[0].allowed, [0, 1, 2])
}

///|
test "wb: parent, child and sibling scopes own independent copy-on-write state" {
  let resolver = wb_make_resolver([(["t"], ["id", "amount", "dept"])])
  let parent = wb_resolve_state(resolver, "from t\n")
  let parent_snapshot = parent.scope.clone()
  assert_eq(parent.scope.qualifiers.length(), 1)
  assert_eq(parent.scope.visible.length(), 3)
  // Child: exclude qualified t.amount only.
  let child_raw = resolver.apply_exclude_actions(parent.scope, [
    ExcludeQualified("t", 1),
  ])
  let child_frame = Frame::empty()
  for col in parent.frame.columns {
    match col {
      Single(Some("amount"), _, _) => ()
      _ => child_frame.columns.push(col)
    }
  }
  let child_scope = resolver.reconcile_scope(child_frame, child_raw)
  assert_eq(child_scope.qualifiers.length(), 1)
  assert_eq(child_scope.qualifiers[0].allowed, [0, 2])
  assert_eq(child_scope.visible.length(), 2)
  // Sibling: exclude the whole t alias.
  let sibling_raw = resolver.apply_exclude_actions(parent.scope, [
    ExcludeAlias("t"),
  ])
  let sibling_scope = resolver.reconcile_scope(Frame::empty(), sibling_raw)
  assert_eq(sibling_scope.qualifiers.length(), 0)
  assert_eq(sibling_scope.visible.length(), 0)
  // Parent and its snapshot are completely unchanged by both children.
  assert_eq(parent.scope.qualifiers.length(), 1)
  assert_eq(parent.scope.qualifiers[0].allowed, [0, 1, 2])
  assert_eq(parent.scope.visible.length(), 3)
  assert_eq(parent_snapshot.qualifiers.length(), 1)
  assert_eq(parent_snapshot.qualifiers[0].allowed, [0, 1, 2])
  assert_eq(parent_snapshot.visible.length(), 3)
  // Single-column and wildcard expansion share the child's unified view.
  let child_view = resolver.effective_qualified_columns(
    child_frame, child_scope, "t",
  )
  assert_eq(child_view.length(), 2)
  match child_view[0] {
    Single(Some("id"), 0, Some("t")) => ()
    _ => fail("expected child view to begin with id")
  }
  match child_view[1] {
    Single(Some("dept"), 2, Some("t")) => ()
    _ => fail("expected child view to retain dept")
  }
  guard resolver.lookup_qualified_with_schema(
      child_frame, child_scope, "t", "amount",
    )
    is NotFound else {
    fail("excluded t.amount must not resolve")
  }
  guard resolver.lookup_qualified_with_schema(
      child_frame, child_scope, "t", "id",
    )
    is FoundSingle(0, _, _) else {
    fail("retained t.id must resolve")
  }
}

///|
test "wb: fully exited qualifier is removed and same-alias new instance does not see it" {
  let resolver = wb_make_resolver([
    (["t"], ["id", "amount", "dept"]),
    (["u"], ["k", "amount"]),
    (["v"], ["id", "amount"]),
  ])
  let joined = wb_resolve_state(resolver, "from t\njoin u (t.id == u.k)\n")
  assert_eq(joined.scope.qualifiers.length(), 2)
  let old_u_qid = joined.scope.qualifiers[1].id
  let excl = resolver.apply_exclude_actions(joined.scope, [ExcludeAlias("u")])
  let t_only = Frame::empty()
  for col in joined.frame.columns {
    match col {
      Single(_, _, Some("u")) | All(Some("u"), _, _, _) => ()
      _ => t_only.columns.push(col)
    }
  }
  let after = resolver.reconcile_scope(t_only, excl)
  assert_eq(after.qualifiers.length(), 1)
  assert_eq(after.qualifiers[0].alias_name, Some("t"))
  // The exited u binding is no longer part of current qualifier candidates.
  assert_eq(after.qualifiers_for_alias("u").length(), 0)
  // A fresh same-alias instance gets a new identity and its own slots.
  let fresh = wb_resolve_state(
    resolver, "from t\njoin u = v (t.id + 2 == u.id)\n",
  )
  let fresh_u = fresh.scope.qualifiers_for_alias("u")
  assert_eq(fresh_u.length(), 1)
  assert_true(fresh_u[0].id != old_u_qid)
  let fresh_u_cids = wb_slot_cids(fresh_u[0].original)
  assert_eq(fresh_u_cids.length(), 2)
  // Expansion resolves only fresh u columns, never the old u instance.
  let fresh_frame = wb_alias_frame(fresh.frame, "u")
  let fresh_view = resolver.effective_qualified_columns(
    fresh_frame,
    fresh.scope,
    "u",
  )
  let fresh_view_cids : Array[Int32] = []
  for col in fresh_view {
    match col {
      Single(_, cid, Some(a)) if a == "u" => fresh_view_cids.push(cid)
      _ => ()
    }
  }
  assert_eq(fresh_view_cids, fresh_u_cids)
}

///|
test "wb: multi-source re-alias keeps per-slot wildcard physical origins" {
  let resolver = wb_make_resolver([])
  let joined = wb_resolve_state(
    resolver, "from e = t\njoin d = u (e.id == d.k)\n",
  )
  let (w_scope, _w_qid) = resolver.bind_current_relation_as_alias(
    "w",
    joined.frame.columns,
  )
  let w_b = w_scope.qualifiers[0]
  let wildcards : Array[(Int32, Int32, Int32)] = []
  for slot in w_b.original {
    match slot {
      SourceWildcard(wc, tid, tref) => wildcards.push((wc, tid, tref))
      SourceField(_, _, _, _) => ()
    }
  }
  assert_true(wildcards.length() >= 2)
  // Two open wildcard slots keep distinct physical table/ref origins; none is
  // collapsed onto frame.inputs[0].
  let first = wildcards[0]
  let second = wildcards[1]
  assert_true(first.1 != second.1 || first.2 != second.2)
  let expanded = resolver.effective_qualified_columns(
    wb_alias_frame(joined.frame, "w"),
    w_scope,
    "w",
  )
  let expanded_origins : Array[(Int32, Int32)] = []
  for col in expanded {
    match col {
      All(Some("w"), tid, tref, _) => expanded_origins.push((tid, tref))
      _ => ()
    }
  }
  assert_true(expanded_origins.length() >= 2)
  assert_true(expanded_origins[0] != expanded_origins[1])
}

///|
test "wb: WB-R3-01 distinct logical instances own distinct CID sets" {
  let resolver = wb_make_resolver([
    (["t"], ["id", "amount", "dept"]),
    (["u"], ["k", "amount"]),
  ])
  let st = wb_resolve_state(resolver, "from a = t\njoin b = t (a.id == b.id)\n")
  assert_eq(st.scope.qualifiers.length(), 2)
  let qa = st.scope.qualifiers[0]
  let qb = st.scope.qualifiers[1]
  assert_eq(qa.alias_name, Some("a"))
  assert_eq(qb.alias_name, Some("b"))
  assert_true(qa.id != qb.id)
  let a_cids = wb_slot_cids(qa.original)
  let b_cids = wb_slot_cids(qb.original)
  assert_eq(a_cids.length(), 3)
  assert_eq(b_cids.length(), 3)
  for c in a_cids {
    assert_true(!b_cids.contains(c))
    guard st.scope.owner_for(c) is Some(owner) else {
      fail("WB-R3-01: missing owner for left CID")
    }
    assert_true(owner == qa.id)
  }
  for c in b_cids {
    assert_true(!a_cids.contains(c))
    guard st.scope.owner_for(c) is Some(owner) else {
      fail("WB-R3-01: missing owner for right CID")
    }
    assert_true(owner == qb.id)
  }
}

///|
test "wb: WB-R3-02 same physical source in two scopes with different aliases stays isolated" {
  let resolver = wb_make_resolver([(["t"], ["id", "amount", "dept"])])
  let st = wb_resolve_state(resolver, "from t\n")
  let original = st.scope
  let t_binding = original.qualifiers[0]
  let t_qid = t_binding.id
  assert_eq(t_binding.alias_name, Some("t"))
  let (w_scope, w_qid) = resolver.bind_current_relation_as_alias(
    "w",
    st.frame.columns,
  )
  assert_true(w_qid != t_qid)
  assert_eq(w_scope.qualifiers.length(), 1)
  let w_binding = w_scope.qualifiers[0]
  assert_eq(w_binding.alias_name, Some("w"))
  assert_eq(wb_slot_cids(w_binding.original), [0, 1, 2])
  for cid in [0, 1, 2] {
    guard original.owner_for(cid) is Some(o1) else {
      fail("WB-R3-02: original missing owner")
    }
    assert_true(o1 == t_qid)
    guard w_scope.owner_for(cid) is Some(o2) else {
      fail("WB-R3-02: new scope missing owner")
    }
    assert_true(o2 == w_qid)
  }
  // t remains the only qualifier in its own scope; w is the only qualifier in
  // the new scope, so neither alias lookup can see the other's binding.
  assert_eq(original.qualifiers_for_alias("t").length(), 1)
  assert_eq(original.qualifiers_for_alias("w").length(), 0)
  assert_eq(w_scope.qualifiers_for_alias("w").length(), 1)
  assert_eq(w_scope.qualifiers_for_alias("t").length(), 0)
  let t_view = resolver.effective_qualified_columns(st.frame, original, "t")
  let t_view_cids : Array[Int32] = []
  for col in t_view {
    match col {
      Single(_, cid, Some(a)) if a == "t" => t_view_cids.push(cid)
      _ => fail("WB-R3-02: expected named t column")
    }
  }
  assert_eq(t_view_cids, [0, 1, 2])
  let w_frame = wb_alias_frame(st.frame, "w")
  let w_view = resolver.effective_qualified_columns(w_frame, w_scope, "w")
  let w_view_cids : Array[Int32] = []
  for col in w_view {
    match col {
      Single(_, cid, Some(a)) if a == "w" => w_view_cids.push(cid)
      _ => fail("WB-R3-02: expected named w column")
    }
  }
  assert_eq(w_view_cids, [0, 1, 2])
}

///|
test "wb: WB-R3-03 same CID may have different owners in independent scopes" {
  let resolver = wb_make_resolver([(["t"], ["id", "amount", "dept"])])
  let st = wb_resolve_state(resolver, "from t\n")
  let parent_scope = st.scope
  let parent_qid = parent_scope.qualifiers[0].id
  let (child_scope, child_qid) = resolver.bind_current_relation_as_alias(
    "child",
    st.frame.columns,
  )
  assert_true(parent_qid != child_qid)
  assert_eq(wb_slot_cids(parent_scope.qualifiers[0].original), [0, 1, 2])
  assert_eq(wb_slot_cids(child_scope.qualifiers[0].original), [0, 1, 2])
  guard parent_scope.owner_for(0) is Some(o_parent) else {
    fail("WB-R3-03: parent owner missing")
  }
  assert_true(o_parent == parent_qid)
  guard child_scope.owner_for(0) is Some(o_child) else {
    fail("WB-R3-03: child owner missing")
  }
  assert_true(o_child == child_qid)
  assert_true(o_parent != o_child)
  assert_true(parent_scope.owner_is(0, parent_qid))
  assert_true(!parent_scope.owner_is(0, child_qid))
  assert_true(child_scope.owner_is(0, child_qid))
  assert_true(!child_scope.owner_is(0, parent_qid))
}

///|
test "wb: WB-R3-04 parent snapshot survives child rebinding same CID" {
  let resolver = wb_make_resolver([
    (["t"], ["id", "amount", "dept"]),
    (["u"], ["k", "amount"]),
  ])
  let parent = wb_resolve_state(resolver, "from t\n")
  let parent_snapshot = parent.scope.clone()
  let parent_qid = parent.scope.qualifiers[0].id
  let (child_scope, child_qid) = resolver.bind_current_relation_as_alias(
    "child",
    parent.frame.columns,
  )
  assert_true(child_qid != parent_qid)
  guard child_scope.owner_for(0) is Some(child_owner) else {
    fail("WB-R3-04: child owner missing")
  }
  assert_true(child_owner == child_qid)
  // Also mutate the child scope copy via an exclusion; neither the saved
  // snapshot nor the live parent scope may change.
  let excluded_child = resolver.apply_exclude_actions(child_scope, [
    ExcludeAlias("child"),
  ])
  let child_reconciled = resolver.reconcile_scope(
    Frame::empty(),
    excluded_child,
  )
  assert_eq(child_reconciled.qualifiers.length(), 0)
  assert_eq(parent.scope.qualifiers.length(), 1)
  assert_true(parent.scope.qualifiers[0].id == parent_qid)
  assert_eq(parent.scope.qualifiers[0].allowed, [0, 1, 2])
  guard parent.scope.owner_for(0) is Some(o_now) else {
    fail("WB-R3-04: parent live owner missing")
  }
  assert_true(o_now == parent_qid)
  assert_eq(parent_snapshot.qualifiers.length(), 1)
  assert_true(parent_snapshot.qualifiers[0].id == parent_qid)
  assert_eq(parent_snapshot.qualifiers[0].allowed, [0, 1, 2])
  guard parent_snapshot.owner_for(0) is Some(o_snap) else {
    fail("WB-R3-04: parent snapshot owner missing")
  }
  assert_true(o_snap == parent_qid)
  assert_eq(parent_snapshot.visible.length(), 3)
}

///|
test "wb: WB-R3-05 sibling scopes project, exclude and rename independently" {
  let resolver = wb_make_resolver([
    (["t"], ["id", "amount", "dept"]),
    (["u"], ["k", "amount"]),
  ])
  let joined = wb_resolve_state(resolver, "from t\njoin u (t.id == u.k)\n")
  let parent = joined.scope
  assert_eq(parent.qualifiers.length(), 2)
  assert_eq(parent.visible.length(), 5)
  let t_b = parent.qualifiers_for_alias("t")[0]
  let u_b = parent.qualifiers_for_alias("u")[0]
  let t_cids = wb_slot_cids(t_b.original)
  let u_cids = wb_slot_cids(u_b.original)
  assert_eq(t_cids, [0, 1, 2])
  assert_eq(u_cids, [3, 4])
  // Sibling A: exclude qualified t.amount only.
  let a_raw = resolver.apply_exclude_actions(parent, [ExcludeQualified("t", 1)])
  let a_frame = Frame::empty()
  for col in joined.frame.columns {
    match col {
      Single(_, cid, _) if cid == 1 => ()
      _ => a_frame.columns.push(col)
    }
  }
  let a_scope = resolver.reconcile_scope(a_frame, a_raw)
  assert_eq(a_scope.qualifiers.length(), 2)
  let a_t = a_scope.qualifiers_for_alias("t")[0]
  assert_eq(a_t.allowed, [0, 2])
  assert_eq(a_t.state is Active, true)
  assert_true(a_scope.owner_for(1) is None)
  guard a_scope.owner_for(0) is Some(a_id_owner) else {
    fail("WB-R3-05: sibling A lost t.id owner")
  }
  assert_true(a_id_owner == t_b.id)
  guard a_scope.owner_for(3) is Some(a_u_owner) else {
    fail("WB-R3-05: sibling A lost u.k owner")
  }
  assert_true(a_u_owner == u_b.id)
  // Sibling B: exclude the whole u alias.
  let b_raw = resolver.apply_exclude_actions(parent, [ExcludeAlias("u")])
  let b_frame = Frame::empty()
  for col in joined.frame.columns {
    match col {
      Single(_, cid, _) if cid == 3 || cid == 4 => ()
      _ => b_frame.columns.push(col)
    }
  }
  let b_scope = resolver.reconcile_scope(b_frame, b_raw)
  assert_eq(b_scope.qualifiers.length(), 1)
  assert_eq(b_scope.qualifiers_for_alias("u").length(), 0)
  assert_eq(b_scope.qualifiers[0].allowed, [0, 1, 2])
  assert_true(b_scope.owner_for(3) is None)
  assert_true(b_scope.owner_for(4) is None)
  // Sibling C: logical rename to z over all columns.
  let (c_scope, c_qid) = resolver.bind_current_relation_as_alias(
    "z",
    joined.frame.columns,
  )
  assert_eq(c_scope.qualifiers.length(), 1)
  assert_eq(c_scope.qualifiers[0].alias_name, Some("z"))
  assert_eq(wb_slot_cids(c_scope.qualifiers[0].original), [0, 1, 2, 3, 4])
  guard c_scope.owner_for(1) is Some(c_owner) else {
    fail("WB-R3-05: sibling C missing owner")
  }
  assert_true(c_owner == c_qid)
  assert_true(c_qid != t_b.id)
  assert_true(c_qid != u_b.id)
  // Parent is untouched by all three siblings.
  assert_eq(parent.qualifiers.length(), 2)
  assert_eq(parent.qualifiers_for_alias("t")[0].allowed, [0, 1, 2])
  assert_eq(parent.qualifiers_for_alias("u")[0].allowed, [0, 1])
  assert_eq(parent.visible.length(), 5)
  guard parent.owner_for(1) is Some(p_owner) else {
    fail("WB-R3-05: parent lost owner")
  }
  assert_true(p_owner == t_b.id)
}

///|
test "wb: WB-R3-06 same display name computed field does not steal original owners" {
  let resolver = wb_make_resolver([
    (["t"], ["id", "amount", "dept"]),
    (["u"], ["k", "amount"]),
  ])
  let st = wb_resolve_state(
    resolver, "from t\njoin u (t.id == u.k)\nderive { amount = t.amount + u.amount }\n",
  )
  let t_b = st.scope.qualifiers_for_alias("t")[0]
  let u_b = st.scope.qualifiers_for_alias("u")[0]
  assert_eq(wb_slot_cids(t_b.original), [0, 1, 2])
  assert_eq(wb_slot_cids(u_b.original), [3, 4])
  let mut computed_cid = -1
  for col in st.frame.columns {
    match col {
      Single(Some("amount"), cid, None) => computed_cid = cid
      _ => ()
    }
  }
  assert_true(computed_cid >= 0)
  assert_true(computed_cid != 1)
  assert_true(computed_cid != 4)
  // `derive { amount = ... }` replaces the first unqualified-name match in the
  // visible frame (upsert_derived); persistent qualified ownership is carried
  // by q.allowed and immediate visible ownership by scope.visible.
  // upsert_derived drops duplicate Single entries named `amount`, so both
  // physical amount slots leave the unqualified visible frame and their
  // immediate visible owners retire; persistent slots remain in q.allowed.
  assert_true(st.scope.owner_for(1) is None)
  assert_true(st.scope.owner_for(4) is None)
  assert_true(st.scope.owner_for(computed_cid) is None)
  // Persistent qualified ownership still exposes both original t.amount and
  // u.amount through the authoritative qualified lookup entry point.
  let t_view = resolver.effective_qualified_columns(st.frame, st.scope, "t")
  let mut t_amount_ok = false
  for col in t_view {
    match col {
      Single(Some("amount"), 1, Some("t")) => t_amount_ok = true
      _ => ()
    }
  }
  assert_true(t_amount_ok)
  let u_view = resolver.effective_qualified_columns(st.frame, st.scope, "u")
  let mut u_amount_ok = false
  for col in u_view {
    match col {
      Single(Some("amount"), 4, Some("u")) => u_amount_ok = true
      _ => ()
    }
  }
  assert_true(u_amount_ok)
  match
    resolver.lookup_qualified_with_schema(st.frame, st.scope, "t", "amount") {
    FoundSingle(1, _, _) => ()
    _ => fail("WB-R3-06: t.amount qualified lookup did not return cid 1")
  }
  match
    resolver.lookup_qualified_with_schema(st.frame, st.scope, "u", "amount") {
    FoundSingle(4, _, _) => ()
    _ => fail("WB-R3-06: u.amount qualified lookup did not return cid 4")
  }
  // End-to-end legal PRQL path: downstream qualified references after derive
  // must still resolve to the original physical columns, not the computed one.
  let r_down = wb_make_resolver([
    (["t"], ["id", "amount", "dept"]),
    (["u"], ["k", "amount"]),
  ])
  let downstream = wb_resolve_state(
    r_down, "from t\njoin u (t.id == u.k)\nderive { amount = t.amount + u.amount }\nselect { t.amount, u.amount }\n",
  )
  let sel_cids = wb_frame_cids(downstream.frame)
  assert_eq(sel_cids, [1, 4])
}

///|
test "wb: WB-R3-07 logical re-alias followed by physical JOIN keeps original owner" {
  let resolver = wb_make_resolver([
    (["t"], ["id", "amount", "dept"]),
    (["u"], ["k", "amount"]),
  ])
  let st_t = wb_resolve_state(resolver, "from t\n")
  let (w_scope, w_qid) = resolver.bind_current_relation_as_alias(
    "w",
    st_t.frame.columns,
  )
  assert_eq(w_scope.qualifiers.length(), 1)
  assert_eq(w_scope.qualifiers[0].alias_name, Some("w"))
  let w_frame = wb_alias_frame(st_t.frame, "w")
  let st_u = wb_resolve_state(resolver, "from u\n")
  let u_b = st_u.scope.qualifiers[0]
  assert_eq(u_b.alias_name, Some("u"))
  // Combine the re-aliased logical view with a new physical JOIN instance.
  let merged = Frame::empty()
  for col in w_frame.columns {
    merged.columns.push(col)
  }
  for col in st_u.frame.columns {
    merged.columns.push(col)
  }
  let combined = resolver.combine_join_scopes(merged, w_scope, st_u.scope)
  assert_eq(combined.qualifiers.length(), 2)
  assert_eq(combined.qualifiers_for_alias("w").length(), 1)
  assert_eq(combined.qualifiers_for_alias("u").length(), 1)
  assert_eq(combined.qualifiers_for_alias("t").length(), 0)
  let w_after = combined.qualifiers_for_alias("w")[0]
  assert_true(w_after.id == w_qid)
  let u_after = combined.qualifiers_for_alias("u")[0]
  assert_true(u_after.id == u_b.id)
  for cid in [0, 1, 2] {
    guard combined.owner_for(cid) is Some(o) else {
      fail("WB-R3-07: lost w owner after JOIN")
    }
    assert_true(o == w_qid)
  }
  for cid in wb_slot_cids(u_after.original) {
    guard combined.owner_for(cid) is Some(o) else {
      fail("WB-R3-07: lost u owner after JOIN")
    }
    assert_true(o == u_b.id)
  }
  // The previously returned re-alias scope snapshot is unchanged as well.
  assert_eq(w_scope.qualifiers.length(), 1)
  assert_eq(wb_slot_cids(w_scope.qualifiers[0].original), [0, 1, 2])
}

///|
test "wb: WB-R3-08 retired persistent slots and visible ownership expire separately" {
  let resolver = wb_make_resolver([(["t"], ["id", "amount", "dept"])])
  let st = wb_resolve_state(resolver, "from t\n")
  let scope0 = st.scope
  let old_qid = scope0.qualifiers[0].id
  // Clear all persistent allowed slots; the binding becomes Retired while its
  // immediately visible owners still exist until the frame drops the columns.
  let retired_raw = resolver.apply_exclude_actions(scope0, [
    ExcludeQualified("t", 0),
    ExcludeQualified("t", 1),
    ExcludeQualified("t", 2),
  ])
  let retired_b = retired_raw.qualifiers[0]
  assert_eq(retired_b.allowed.length(), 0)
  match retired_b.state {
    Retired => ()
    Active => fail("WB-R3-08: expected retired binding")
  }
  // Keep only t.id in the frame: immediate ownership keeps the retired binding.
  let id_frame = Frame::empty()
  id_frame.columns.push(Single(Some("id"), 0, Some("t")))
  let mid = resolver.reconcile_scope(id_frame, retired_raw)
  assert_eq(mid.qualifiers.length(), 1)
  assert_eq(mid.visible.length(), 1)
  guard mid.owner_for(0) is Some(mid_owner) else {
    fail("WB-R3-08: retired visible owner missing")
  }
  assert_true(mid_owner == old_qid)
  // Qualified view still exposes the immediately visible id despite no persistent slot.
  let mid_view = resolver.effective_qualified_columns(id_frame, mid, "t")
  assert_eq(mid_view.length(), 1)
  match mid_view[0] {
    Single(Some("id"), 0, Some("t")) => ()
    _ => fail("WB-R3-08: expected immediately visible id")
  }
  // Once the last visible column leaves, the retired binding is fully gone.
  let gone = resolver.reconcile_scope(Frame::empty(), mid)
  assert_eq(gone.qualifiers.length(), 0)
  assert_eq(gone.visible.length(), 0)
  // A fresh physical instance of the same alias gets a new identity, new CIDs
  // and cannot revive the old retired owner.
  let fresh = wb_resolve_state(resolver, "from t\n")
  let fresh_b = fresh.scope.qualifiers[0]
  assert_true(fresh_b.id != old_qid)
  let fresh_cids = wb_slot_cids(fresh_b.original)
  assert_true(!fresh_cids.contains(0))
  assert_true(!fresh_cids.contains(1))
  assert_true(!fresh_cids.contains(2))
  for cid in fresh_cids {
    guard fresh.scope.owner_for(cid) is Some(o) else {
      fail("WB-R3-08: new instance missing owner")
    }
    assert_true(o == fresh_b.id)
  }
  assert_true(fresh.scope.owner_for(0) is None)
  // Original scope snapshot still Active with all persistent slots.
  assert_eq(scope0.qualifiers[0].allowed, [0, 1, 2])
  match scope0.qualifiers[0].state {
    Active => ()
    Retired => fail("WB-R3-08: original scope mutated")
  }
}

///|
test "wb: WB-R3-09 self-join instances isolate TableRefId, CIDs and qualified lookup" {
  let resolver = wb_make_resolver([(["t"], ["id", "amount", "dept"])])
  let st = wb_resolve_state(resolver, "from a = t\njoin b = t (a.id == b.id)\n")
  assert_eq(st.frame.inputs.length(), 2)
  assert_eq(st.frame.inputs[0].table_id, st.frame.inputs[1].table_id)
  assert_true(
    st.frame.inputs[0].table_ref_id != st.frame.inputs[1].table_ref_id,
  )
  let a_b = st.scope.qualifiers_for_alias("a")[0]
  let b_b = st.scope.qualifiers_for_alias("b")[0]
  let a_cids = wb_slot_cids(a_b.original)
  let b_cids = wb_slot_cids(b_b.original)
  assert_eq(a_cids.length(), 3)
  assert_eq(b_cids.length(), 3)
  for c in a_cids {
    assert_true(!b_cids.contains(c))
  }
  let a_id = match
    resolver.lookup_qualified_with_schema(st.frame, st.scope, "a", "id") {
    FoundSingle(cid, _, _) => cid
    _ => abort("WB-R3-09: a.id not found")
  }
  let b_id = match
    resolver.lookup_qualified_with_schema(st.frame, st.scope, "b", "id") {
    FoundSingle(cid, _, _) => cid
    _ => abort("WB-R3-09: b.id not found")
  }
  assert_true(a_id != b_id)
  assert_true(a_cids.contains(a_id))
  assert_true(b_cids.contains(b_id))
  let a_amount = match
    resolver.lookup_qualified_with_schema(st.frame, st.scope, "a", "amount") {
    FoundSingle(cid, _, _) => cid
    _ => abort("WB-R3-09: a.amount not found")
  }
  let b_amount = match
    resolver.lookup_qualified_with_schema(st.frame, st.scope, "b", "amount") {
    FoundSingle(cid, _, _) => cid
    _ => abort("WB-R3-09: b.amount not found")
  }
  assert_true(a_amount != b_amount)
  // Excluding b.amount leaves a.amount untouched in both ownership and lookup.
  let raw = resolver.apply_exclude_actions(st.scope, [
    ExcludeQualified("b", b_amount),
  ])
  let next_frame = Frame::empty()
  for col in st.frame.columns {
    match col {
      Single(_, cid, _) if cid == b_amount => ()
      _ => next_frame.columns.push(col)
    }
  }
  let limited = resolver.reconcile_scope(next_frame, raw)
  guard limited.owner_for(a_amount) is Some(a_owner) else {
    fail("WB-R3-09: a.amount owner lost")
  }
  assert_true(a_owner == a_b.id)
  assert_true(limited.owner_for(b_amount) is None)
  let a_still = match
    resolver.lookup_qualified_with_schema(next_frame, limited, "a", "amount") {
    FoundSingle(cid, _, _) => cid
    _ => abort("WB-R3-09: a.amount lookup lost")
  }
  assert_eq(a_still, a_amount)
  match
    resolver.lookup_qualified_with_schema(next_frame, limited, "b", "amount") {
    NotFound => ()
    _ => fail("WB-R3-09: excluded b.amount still resolves")
  }
  // Saved full scope still owns b.amount under b.
  guard st.scope.owner_for(b_amount) is Some(b_owner) else {
    fail("WB-R3-09: saved b.amount owner missing")
  }
  assert_true(b_owner == b_b.id)
}

///|
test "wb: WB-R3-10 multi-source logical output keeps per-field physical origins" {
  let resolver = wb_make_resolver([
    (["t"], ["id", "amount", "dept"]),
    (["u"], ["k", "amount"]),
  ])
  let joined = wb_resolve_state(
    resolver, "from e = t\njoin d = u (e.id == d.k)\nderive { total = e.amount + d.amount }\n",
  )
  assert_eq(joined.frame.inputs.length(), 2)
  let e_input = joined.frame.inputs[0]
  let d_input = joined.frame.inputs[1]
  assert_true(e_input.table_ref_id != d_input.table_ref_id)
  let (w_scope, _w_qid) = resolver.bind_current_relation_as_alias(
    "w",
    joined.frame.columns,
  )
  let w_b = w_scope.qualifiers[0]
  assert_eq(w_b.alias_name, Some("w"))
  assert_eq(w_b.original.length(), 6)
  let mut physical_seen = 0
  let mut computed_seen = 0
  for slot in w_b.original {
    match slot {
      SourceField(_, _, tid, tref) =>
        if tid == -1 && tref == -1 {
          computed_seen += 1
        } else {
          physical_seen += 1
        }
      _ => fail("WB-R3-10: expected closed SourceField slots")
    }
  }
  // Five physical columns from two sources plus one computed `total`.
  assert_eq(physical_seen, 5)
  assert_eq(computed_seen, 1)
  let mut e_fields = 0
  let mut d_fields = 0
  let mut computed_fields = 0
  for idx, slot in w_b.original {
    match slot {
      SourceField(name, _, tid, tref) =>
        if tid == -1 && tref == -1 {
          computed_fields += 1
        } else if tid == e_input.table_id && tref == e_input.table_ref_id {
          e_fields += 1
          assert_true(
            name == Some("id") || name == Some("amount") || name == Some("dept"),
          )
        } else if tid == d_input.table_id && tref == d_input.table_ref_id {
          d_fields += 1
          assert_true(name == Some("k") || name == Some("amount"))
        } else {
          fail("WB-R3-10: unexpected physical origin for slot")
        }
      _ => fail("WB-R3-10: expected SourceField")
    }
    let _ = idx
  }
  assert_eq(e_fields, 3)
  assert_eq(d_fields, 2)
  assert_eq(computed_fields, 1)
}

///|
test "wb: WB-R3-11 dedup of repeated direct, qualified wildcard and mixed projections" {
  // Each sub-case uses a fresh resolver so physical CID allocation starts at 0.
  let r1 = wb_make_resolver([(["t"], ["id", "amount", "dept"])])
  // Direct repeats: same CID keeps first position and dedups.
  let direct = wb_resolve_state(r1, "from t\nselect {id, id, amount}\n")
  assert_eq(wb_frame_cids(direct.frame), [0, 1])
  assert_eq(direct.scope.qualifiers.length(), 1)
  let d_b = direct.scope.qualifiers[0]
  // Unqualified select items retire persistent qualified slots (documented
  // apply_select contract); immediate visible ownership remains per CID.
  assert_eq(d_b.allowed, [])
  assert_true(d_b.state is Retired)
  assert_eq(direct.scope.visible.length(), 2)
  for cid in [0, 1] {
    guard direct.scope.owner_for(cid) is Some(o) else {
      fail("WB-R3-11: direct missing owner")
    }
    assert_true(o == d_b.id)
  }
  match r1.lookup_qualified_with_schema(direct.frame, direct.scope, "t", "id") {
    FoundSingle(0, _, _) => ()
    _ => fail("WB-R3-11: direct t.id lookup failed")
  }

  // Qualified wildcard plus overlapping direct columns dedups on closed schema.
  let r2 = wb_make_resolver([(["t"], ["id", "amount", "dept"])])
  let qual = wb_resolve_state(r2, "from t\nselect {t.*, t.id, t.amount}\n")
  assert_eq(wb_frame_cids(qual.frame), [0, 1, 2])
  let q_b = qual.scope.qualifiers[0]
  assert_eq(q_b.allowed, [0, 1, 2])
  assert_eq(qual.scope.visible.length(), 3)
  match r2.lookup_qualified_with_schema(qual.frame, qual.scope, "t", "amount") {
    FoundSingle(1, _, _) => ()
    _ => fail("WB-R3-11: wildcard t.amount lookup failed")
  }

  // Mixed unqualified/qualified projection dedups frame CIDs and records each
  // visible CID at most once in scope.visible.
  let r3 = wb_make_resolver([(["t"], ["id", "amount", "dept"])])
  let mixed = wb_resolve_state(r3, "from t\nselect {id, t.*, amount, dept}\n")
  let mixed_cids = wb_frame_cids(mixed.frame)
  assert_eq(mixed_cids.length(), 3)
  // Mixed unqualified items demote colliding persistent slots to anonymous
  // computed aliases in apply_select; visible ownership covers exactly the
  // CIDs actually present in mixed.frame with zero duplicate rows.
  let expected_vis : Array[Int32] = []
  for c in mixed_cids {
    assert_true(!expected_vis.contains(c))
    expected_vis.push(c)
    guard mixed.scope.owner_for(c) is Some(o) else {
      fail("WB-R3-11: mixed visible cid missing owner")
    }
    assert_true(o == mixed.scope.qualifiers[0].id)
  }
  assert_eq(mixed.scope.visible.length(), mixed_cids.length())
  assert_eq(mixed.scope.qualifiers.length(), 1)
  // No duplicate visible ownership rows were created for any CID.
  let seen_visible : Array[Int32] = []
  for v in mixed.scope.visible {
    assert_true(!seen_visible.contains(v.cid))
    seen_visible.push(v.cid)
  }
  assert_eq(seen_visible.length(), mixed_cids.length())
}

///|
test "wb: WB-R3-12 old alias exit does not transfer owner to a later same-name alias" {
  let resolver = wb_make_resolver([
    (["t"], ["id", "amount", "dept"]),
    (["u"], ["k", "amount"]),
    (["v"], ["id", "amount"]),
  ])
  let joined = wb_resolve_state(resolver, "from t\njoin u (t.id == u.k)\n")
  let old_scope = joined.scope
  let old_u = old_scope.qualifiers_for_alias("u")[0]
  let old_u_qid = old_u.id
  let old_u_cids = wb_slot_cids(old_u.original)
  assert_eq(old_u_cids.length(), 2)
  let excl = resolver.apply_exclude_actions(old_scope, [ExcludeAlias("u")])
  let t_only = Frame::empty()
  for col in joined.frame.columns {
    match col {
      Single(_, cid, _) if old_u_cids.contains(cid) => ()
      _ => t_only.columns.push(col)
    }
  }
  let after = resolver.reconcile_scope(t_only, excl)
  assert_eq(after.qualifiers.length(), 1)
  assert_eq(after.qualifiers_for_alias("u").length(), 0)
  for cid in old_u_cids {
    assert_true(after.owner_for(cid) is None)
  }
  // A fresh alias `u` bound to a different physical relation gets a new
  // QualifierId; it never inherits the exited owner or its CIDs.
  let fresh = wb_resolve_state(resolver, "from t\njoin u = v (t.id == u.id)\n")
  let fresh_u_list = fresh.scope.qualifiers_for_alias("u")
  assert_eq(fresh_u_list.length(), 1)
  let fresh_u = fresh_u_list[0]
  assert_true(fresh_u.id != old_u_qid)
  let fresh_u_cids = wb_slot_cids(fresh_u.original)
  assert_eq(fresh_u_cids.length(), 2)
  for cid in fresh_u_cids {
    assert_true(!old_u_cids.contains(cid))
    guard fresh.scope.owner_for(cid) is Some(o) else {
      fail("WB-R3-12: fresh alias missing owner")
    }
    assert_true(o == fresh_u.id)
  }
  for cid in old_u_cids {
    assert_true(fresh.scope.owner_for(cid) is None)
  }
  // The old joined scope snapshot still has its old u binding and owners.
  assert_eq(old_scope.qualifiers.length(), 2)
  guard old_scope.owner_for(old_u_cids[0]) is Some(old_owner) else {
    fail("WB-R3-12: old snapshot owner missing")
  }
  assert_true(old_owner == old_u_qid)
}

///|
fn wb_try_resolve_state(
  resolver : Resolver,
  source : String,
) -> Result[PipelineState, SemanticError] {
  let limits = @rq.CompileLimits::default()
  let program = match @syntax.parse_with_limits(source, limits.parse) {
    Ok(p) => p
    Err(_) => abort("wb_try parse failed")
  }
  let expr = match program.stmts[0].kind {
    Query(e) => e
    _ => abort("wb_try expected query statement")
  }
  let ctx : EvalCtx = {
    env: Env::new(None),
    active_calls: [],
    active_vars: [],
  }
  resolver.resolve_pipeline_state(expr, ctx, None)
}

///|
fn wb_try_resolve_program(
  resolver : Resolver,
  source : String,
) -> Result[@rq.Query, SemanticError] {
  let limits = @rq.CompileLimits::default()
  let program = match @syntax.parse_with_limits(source, limits.parse) {
    Ok(p) => p
    Err(_) => abort("wb_try program parse failed")
  }
  resolver.resolve_program_inner(program)
}

///|
test "wb: WB-5B-01 CLOSED initial schema certainty propagates to recursive self_ref" {
  let resolver = wb_make_resolver([(["t"], ["id", "amount", "dept"])])
  let state = wb_resolve_state(resolver, "from t\nloop (filter false)\n")
  guard state.transforms[0] is From(loop_tref) else {
    fail("WB-5B-01: expected From(loop_tref)")
  }
  guard resolver.tables[loop_tref.source].relation.kind is Loop(_, self_ref, _) else {
    fail("WB-5B-01: expected Loop relation kind")
  }
  assert_eq(self_ref.columns.length(), 3)
  for pair in self_ref.columns {
    let (_, cid) = pair
    assert_true(resolver.binding_for_cid(cid).schema_backed)
  }
}

///|
test "wb: WB-5B-02 LOOP output LoopCol registers explicit FieldBinding" {
  let resolver = wb_make_resolver([(["t"], ["id", "amount", "dept"])])
  let state = wb_resolve_state(resolver, "from t\nloop (filter false)\n")
  for col in state.frame.columns {
    match col {
      Single(_, cid, _) => {
        assert_true(resolver.field_bindings.get(cid) is Some(_))
        let binding = resolver.binding_for_cid(cid)
        assert_true(binding.schema_backed)
        assert_true(binding.provenance is ExportedBinding)
      }
      All(_, _, _, _) =>
        fail("WB-5B-02: unexpected wildcard in closed loop output")
    }
  }
}

///|
test "wb: WB-5B-03 LOOP followed by new OPEN wildcard does not mark it resolved" {
  let resolver = wb_make_resolver([(["t"], ["id", "amount", "dept"])])
  let state = wb_resolve_state(
    resolver, "from t\nloop (filter false)\njoin u (this.id == that.k)\n",
  )
  let lookup = resolver.lookup_unqualified_frame(state.frame, "amount")
  assert_true(lookup is Ambiguous(_))
  let res = wb_try_resolve_state(
    resolver, "from t\nloop (filter false)\njoin u (this.id == that.k)\nselect {amount}\n",
  )
  match res {
    Err(e) => assert_eq(e.code, AmbiguousColumn)
    Ok(_) =>
      fail(
        "WB-5B-03: expected ambiguous_column for amount after loop + OPEN join",
      )
  }
}

///|
test "wb: WB-5B-04 LOOP old input qualifier exits" {
  let resolver = wb_make_resolver([(["t"], ["id", "amount", "dept"])])
  for
    src in [
      "from t\nloop (filter false)\nselect {t.*}\n", "from t\nloop (filter false)\nselect {t.amount}\n",
    ] {
    match wb_try_resolve_state(resolver, src) {
      Err(e) => assert_eq(e.code, UndefinedIdent)
      Ok(_) => fail("WB-5B-04: expected undefined_ident for exited t qualifier")
    }
  }
  let state = wb_resolve_state(resolver, "from t\nloop (filter false)\n")
  assert_true(
    resolver.lookup_qualified_with_schema(
      state.frame,
      state.scope,
      "t",
      "amount",
    )
    is NotFound,
  )
}

///|
test "wb: WB-5B-05 LOOP output ordinary fields remain accessible" {
  let resolver = wb_make_resolver([(["t"], ["id", "amount", "dept"])])
  let state = wb_resolve_state(
    resolver, "from t\nloop (filter false)\nselect {id, amount}\n",
  )
  assert_eq(state.frame.columns.length(), 2)
  for name in ["id", "amount"] {
    guard resolver.lookup_unqualified_frame(state.frame, name)
      is FoundSingle(cid, _, _) else {
      fail("WB-5B-05: expected FoundSingle for loop output field")
    }
    assert_true(resolver.binding_for_cid(cid).schema_backed)
  }
}

///|
test "wb: WB-5B-06 logical re-alias after LOOP preserves field certainty" {
  let resolver = wb_make_resolver([(["t"], ["id", "amount", "dept"])])
  let loop_state = wb_resolve_state(resolver, "from t\nloop (filter false)\n")
  let (realiased_scope, _) = resolver.register_output_qualifier(
    "x",
    loop_state.frame.columns,
  )
  let realiased = wb_alias_frame(loop_state.frame, "x")
  guard resolver.lookup_qualified_with_schema(
      realiased, realiased_scope, "x", "amount",
    )
    is FoundSingle(_, _, _) else {
    fail("WB-5B-06: expected x.amount after re-alias")
  }
  let res = wb_try_resolve_program(
    resolver, "let q = (from t\nloop (filter false))\nfrom x = q\njoin u (x.id == u.k)\nselect {amount}\n",
  )
  match res {
    Err(e) => assert_eq(e.code, AmbiguousColumn)
    Ok(_) =>
      fail("WB-5B-06: expected ambiguous amount after loop LET rebind + OPEN u")
  }
  let ok_res = wb_try_resolve_program(
    resolver, "let q = (from t\nloop (filter false))\nfrom x = q\njoin u (x.id == u.k)\nselect {x.amount}\n",
  )
  assert_true(ok_res is Ok(_))
}

///|
test "wb: WB-5B-07 recursive wildcard has independent origin on new loop instance" {
  let resolver = wb_make_resolver([])
  let init_state = wb_resolve_state(resolver, "from t\n")
  guard init_state.frame.columns[0] is All(_, _, _, init_wc) else {
    fail("WB-5B-07: expected initial wildcard")
  }
  let init_origin = resolver.origin_for_wildcard(init_wc)
  let loop_state = wb_resolve_state(resolver, "from t\nloop (filter false)\n")
  guard loop_state.transforms[0] is From(loop_tref) else {
    fail("WB-5B-07: expected From(loop_tref)")
  }
  guard resolver.tables[loop_tref.source].relation.kind is Loop(_, self_ref, _) else {
    fail("WB-5B-07: expected Loop relation")
  }
  guard loop_state.frame.columns[0] is All(_, _, _, out_wc) else {
    fail("WB-5B-07: expected loop output wildcard")
  }
  let out_origin = resolver.origin_for_wildcard(out_wc)
  assert_true(out_origin != init_origin)
  let mut found_self_wc = false
  for fc in self_ref.columns {
    match fc.0 {
      Wildcard => {
        found_self_wc = true
        let self_origin = resolver.origin_for_wildcard(fc.1)
        assert_true(self_origin != init_origin)
        assert_true(self_origin != out_origin)
      }
      Single(_) => ()
    }
  }
  assert_true(found_self_wc)
}

///|
test "wb: WB-5B-08 distinct relation instances never share wildcard origin" {
  let resolver = wb_make_resolver([])
  let s1 = wb_resolve_state(resolver, "from t\n")
  let s2 = wb_resolve_state(resolver, "from t\n")
  guard s1.frame.columns[0] is All(_, _, tref1, wc1) else {
    fail("WB-5B-08: expected first wildcard")
  }
  guard s2.frame.columns[0] is All(_, _, tref2, wc2) else {
    fail("WB-5B-08: expected second wildcard")
  }
  assert_true(tref1 != tref2)
  assert_true(
    resolver.origin_for_wildcard(wc1) != resolver.origin_for_wildcard(wc2),
  )
  let s3 = wb_resolve_state(resolver, "from t\nloop (filter false)\n")
  guard s3.frame.columns[0] is All(_, _, loop_tref, loop_wc) else {
    fail("WB-5B-08: expected loop wildcard")
  }
  assert_true(loop_tref != tref1)
  assert_true(
    resolver.origin_for_wildcard(loop_wc) != resolver.origin_for_wildcard(wc1),
  )
}

///|
test "wb: WB-5B-09 GROUP key restoration does not revive excluded sibling fields" {
  let resolver = wb_make_resolver([(["t"], ["id", "amount", "dept"])])
  let state = wb_resolve_state(
    resolver, "from t\ngroup dept (\n  select !{amount}\n  select !{dept}\n)\n",
  )
  let names : Array[String] = []
  for col in state.frame.columns {
    match col {
      Single(Some(n), _, _) => names.push(n)
      _ => ()
    }
  }
  assert_true(names.contains("dept"))
  assert_true(names.contains("id"))
  assert_true(!names.contains("amount"))
}

///|
test "wb: WB-5B-10 AGGREGATE does not restore old non-group row fields" {
  let resolver = wb_make_resolver([(["t"], ["id", "amount", "dept"])])
  let state = wb_resolve_state(
    resolver, "from t\ngroup dept (\n  aggregate {total = sum amount}\n)\n",
  )
  assert_eq(state.frame.columns.length(), 2)
  assert_true(
    resolver.lookup_qualified_with_schema(
      state.frame,
      state.scope,
      "t",
      "amount",
    )
    is NotFound,
  )
  assert_true(
    resolver.lookup_qualified_with_schema(
      state.frame,
      state.scope,
      "t",
      "total",
    )
    is NotFound,
  )
  assert_true(
    resolver.lookup_qualified_with_schema(state.frame, state.scope, "t", "dept")
    is FoundSingle(_, _, _),
  )
}

///|
test "wb: WB-5B-11 SET OPERATION output keeps evidence while old qualifier exits" {
  let resolver = wb_make_resolver([(["t"], ["id", "amount", "dept"])])
  let state = wb_resolve_state(
    resolver, "from t\nselect {id, amount}\nappend (from t | select {id, amount})\njoin u (this.id == that.k)\n",
  )
  assert_true(
    resolver.lookup_qualified_with_schema(state.frame, state.scope, "t", "id")
    is NotFound,
  )
  assert_true(
    resolver.lookup_unqualified_frame(state.frame, "amount") is Ambiguous(_),
  )
  for col in state.frame.columns {
    match col {
      Single(Some("amount"), cid, _) =>
        assert_true(resolver.binding_for_cid(cid).schema_backed)
      _ => ()
    }
  }
}

///|
test "wb: WB-5B-12 unrelated catalog entries do not change schema certainty" {
  let r1 = wb_make_resolver([(["t"], ["id", "amount", "dept"])])
  let r2 = wb_make_resolver([
    (["t"], ["id", "amount", "dept"]),
    (["v"], ["id", "amount", "dept"]),
  ])
  let src = "from t\nloop (filter false)\njoin u (this.id == that.k)\n"
  let s1 = wb_resolve_state(r1, src)
  let s2 = wb_resolve_state(r2, src)
  assert_true(s1.scope.qualifiers_for_alias("u").length() == 1)
  assert_true(s2.scope.qualifiers_for_alias("u").length() == 1)
  assert_true(r1.lookup_unqualified_frame(s1.frame, "amount") is Ambiguous(_))
  assert_true(r2.lookup_unqualified_frame(s2.frame, "amount") is Ambiguous(_))
  let mut cid1 : Int32 = -1
  let mut cid2 : Int32 = -1
  for c in s1.frame.columns {
    match c {
      Single(Some("amount"), cc, _) => cid1 = cc
      _ => ()
    }
  }
  for c in s2.frame.columns {
    match c {
      Single(Some("amount"), cc, _) => cid2 = cc
      _ => ()
    }
  }
  assert_true(cid1 >= 0)
  assert_true(cid2 >= 0)
  assert_eq(
    r1.binding_for_cid(cid1).schema_backed,
    r2.binding_for_cid(cid2).schema_backed,
  )
}

///|
/// Resolve a multi-statement program containing `let` bindings and a final query
/// through the real `register_var_def` and `resolve_pipeline_state` production
/// paths, returning the final pipeline state for field-binding inspection.
fn wb_try_resolve_prog_state(
  resolver : Resolver,
  source : String,
) -> Result[PipelineState, SemanticError] {
  let limits = @rq.CompileLimits::default()
  let program = match @syntax.parse_with_limits(source, limits.parse) {
    Ok(p) => p
    Err(_) => abort("wb prog parse failed")
  }
  let root_env = Env::new(None)
  let mut last_expr : @syntax.Expr? = None
  for stmt in program.stmts {
    match stmt.kind {
      VarDef(name, expr, var_kind) =>
        match
          resolver.register_var_def(root_env, name, expr, var_kind, stmt.span) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
      Query(e) => last_expr = Some(e)
      _ => ()
    }
  }
  let expr = match last_expr {
    Some(e) => e
    None => abort("wb prog expected query statement")
  }
  let ctx : EvalCtx = { env: root_env, active_calls: [], active_vars: [], }
  resolver.resolve_pipeline_state(expr, ctx, None)
}

///|
fn wb_cid_of(frame : Frame, name : String) -> Int32 {
  for col in frame.columns {
    match col {
      Single(Some(n), cid, _) if n == name => return cid
      _ => ()
    }
  }
  -1
}

///|
fn wb_tref_id_of(resolver : Resolver, cid : Int32) -> Int32 {
  match resolver.columns[cid].origin {
    TableColumn(_, tref_id, _) => tref_id
    _ => -1
  }
}

///|
test "wb: WB-5B-R2-01 external schema field carries catalog evidence, open wildcard does not" {
  let r = wb_make_resolver([
    (["t"], ["id", "amount", "dept"]),
    (["u"], ["k", "amount"]),
  ])
  let s = wb_resolve_state(r, "from t\n")
  let cid = wb_cid_of(s.frame, "amount")
  assert_true(cid >= 0)
  let b = r.binding_for_cid(cid)
  assert_true(b.schema_backed)
  assert_true(b.catalog_backed)
  let su = wb_resolve_state(r, "from u\n")
  assert_true(r.binding_for_cid(wb_cid_of(su.frame, "amount")).catalog_backed)
  let ro = wb_make_resolver([(["t"], ["id", "amount", "dept"])])
  let so = wb_resolve_state(ro, "from u\n")
  for col in so.frame.columns {
    match col {
      All(_, _, _, wc) => {
        let wb = ro.binding_for_cid(wc)
        assert_false(wb.catalog_backed)
        assert_false(wb.schema_backed)
      }
      Single(_, cid, _) => assert_false(ro.binding_for_cid(cid).catalog_backed)
    }
  }
}

///|
test "wb: WB-5B-R2-02 LET export preserves catalog evidence across new TableRef and CID" {
  let r = wb_make_resolver([(["t"], ["id", "amount", "dept"])])
  let base = wb_resolve_state(r, "from t\n")
  let cid0 = wb_cid_of(base.frame, "amount")
  let tref0 = wb_tref_id_of(r, cid0)
  let st = match wb_try_resolve_prog_state(r, "let q = (from t)\nfrom q\n") {
    Ok(s) => s
    Err(e) => fail("WB-5B-R2-02 resolve failed: " + e.render(""))
  }
  let cid1 = wb_cid_of(st.frame, "amount")
  assert_true(cid1 >= 0)
  assert_true(cid1 != cid0)
  let tref1 = wb_tref_id_of(r, cid1)
  assert_true(tref1 >= 0 && tref1 != tref0)
  assert_false(r.schema_tref_cols.contains(tref1))
  let b = r.binding_for_cid(cid1)
  assert_true(b.schema_backed)
  assert_true(b.catalog_backed)
  // The relation export contract itself carries catalog_backed losslessly.
  let mut saw_export = false
  for rel_export in r.relation_exports.values() {
    for slot in rel_export.slots {
      match slot {
        ExportSingle(_, true, true, _) => saw_export = true
        _ => ()
      }
    }
  }
  assert_true(saw_export)
}

///|
test "wb: WB-5B-R2-03 double LET does not lose applicable catalog evidence" {
  let r = wb_make_resolver([(["t"], ["id", "amount", "dept"])])
  let st = match
    wb_try_resolve_prog_state(
      r, "let a = (from t)\nlet b = (from a)\nfrom b\nloop (filter false)\n",
    ) {
    Ok(s) => s
    Err(e) => fail("WB-5B-R2-03 resolve failed: " + e.render(""))
  }
  let cid = wb_cid_of(st.frame, "amount")
  assert_true(cid >= 0)
  assert_true(r.field_bindings.get(cid) is Some(_))
  let b = r.binding_for_cid(cid)
  assert_true(b.schema_backed)
  assert_true(b.catalog_backed)
  assert_true(r.columns[cid].origin is LoopCol(_, _))
}

///|
test "wb: WB-5B-R2-04 first LOOP output binding is reusable by subsequent LOOPs" {
  let r = wb_make_resolver([(["t"], ["id", "amount", "dept"])])
  let s1 = wb_resolve_state(r, "from t\nloop (filter false)\n")
  let s2 = wb_resolve_state(
    r, "from t\nloop (filter false)\nloop (filter false)\n",
  )
  let s3 = wb_resolve_state(
    r, "from t\nloop (filter false)\nloop (filter false)\nloop (filter false)\n",
  )
  for st in [s1, s2, s3] {
    let cid = wb_cid_of(st.frame, "amount")
    assert_true(cid >= 0)
    assert_true(r.field_bindings.get(cid) is Some(_))
    assert_true(r.columns[cid].origin is LoopCol(_, _))
    let b = r.binding_for_cid(cid)
    assert_true(b.schema_backed)
    assert_true(b.catalog_backed)
    assert_true(b.catalog_backed)
  }
}

///|
test "wb: WB-5B-R2-05 double LOOP does not resolve a newly joined OPEN wildcard" {
  let r = wb_make_resolver([(["t"], ["id", "amount", "dept"])])
  let st = wb_resolve_state(
    r, "from t\nloop (filter false)\nloop (filter false)\njoin u (this.id == that.k)\n",
  )
  let cid = wb_cid_of(st.frame, "amount")
  assert_true(cid >= 0)
  let mut u_origin : Int32 = -1
  for col in st.frame.columns {
    match col {
      All(_, _, _, wc) => u_origin = r.origin_for_wildcard(wc)
      _ => ()
    }
  }
  assert_true(u_origin >= 0)
  let b = r.binding_for_cid(cid)
  assert_false(b.resolved_origins.contains(u_origin))
  assert_true(r.lookup_unqualified_frame(st.frame, "amount") is Ambiguous(_))
}

///|
test "wb: WB-5B-R2-06 APPEND output carries slot catalog evidence into LOOP" {
  let r = wb_make_resolver([(["t"], ["id", "amount", "dept"])])
  let sa = wb_resolve_state(r, "from t\nappend (from t)\n")
  assert_true(r.binding_for_cid(wb_cid_of(sa.frame, "amount")).catalog_backed)
  let sl = wb_resolve_state(r, "from t\nappend (from t)\nloop (filter false)\n")
  let cid = wb_cid_of(sl.frame, "amount")
  assert_true(r.field_bindings.get(cid) is Some(_))
  let b = r.binding_for_cid(cid)
  assert_true(b.schema_backed)
  assert_true(b.catalog_backed)
  // Conservative merge: mixing closed t with OPEN u cannot give both-branch catalog proof.
  let smix = wb_resolve_state(r, "from t\nappend (from u)\n")
  assert_false(r.binding_for_cid(wb_cid_of(smix.frame, "id")).catalog_backed)
}

///|
test "wb: WB-5B-R2-07 re-instantiation and self_ref remap wildcard origins freshly" {
  let r = wb_make_resolver([(["t"], ["id", "amount", "dept"])])
  let a = wb_resolve_state(r, "from u\n")
  let b = wb_resolve_state(r, "from u\n")
  guard a.frame.columns[0] is All(_, _, _, awc) &&
    b.frame.columns[0] is All(_, _, _, bwc) else {
    fail("WB-5B-R2-07 expected open wildcard columns")
  }
  let ao = r.origin_for_wildcard(awc)
  let bo = r.origin_for_wildcard(bwc)
  assert_true(ao >= 0 && bo >= 0 && ao != bo)
  let lp = wb_resolve_state(r, "from u\nloop (filter false)\n")
  guard lp.transforms[0] is From(loop_tref) else {
    fail("WB-5B-R2-07 expected loop From")
  }
  guard r.tables[loop_tref.source].relation.kind is Loop(_, self_ref, _) else {
    fail("WB-5B-R2-07 expected Loop relation")
  }
  let mut self_wc : Int32 = -1
  for rc in self_ref.columns {
    match rc {
      (Wildcard, cid) => self_wc = cid
      _ => ()
    }
  }
  assert_true(self_wc >= 0)
  let so = r.origin_for_wildcard(self_wc)
  assert_true(so >= 0 && so != ao && so != bo)
  assert_true(lp.frame.columns is [All(_, _, _, _)])
}

///|
test "wb: WB-5B-R2-08 pure Literal keeps structure without fake catalog evidence" {
  // Unrelated external schemas are provided on purpose: they must not lend
  // external catalog provenance to inline Literal rows.
  let r = wb_make_resolver([
    (["t"], ["id", "amount", "dept"]),
    (["v"], ["id", "amount", "dept"]),
  ])
  let s = wb_resolve_state(r, "from [{id = 1, amount = 9}]\n")
  let b = r.binding_for_cid(wb_cid_of(s.frame, "amount"))
  assert_true(b.schema_backed)
  assert_false(b.catalog_backed)
  let st = match
    wb_try_resolve_prog_state(
      r, "let q = (from [{id = 1, amount = 9}])\nfrom q\nloop (filter false)\n",
    ) {
    Ok(s) => s
    Err(e) => fail("WB-5B-R2-08 resolve failed: " + e.render(""))
  }
  let bl = r.binding_for_cid(wb_cid_of(st.frame, "amount"))
  assert_false(bl.catalog_backed)
  assert_true(bl.catalog_backed == false)
}

///|
test "wb: WB-5B-R2-09 Literal Computed lacks catalog evidence while schema Computed keeps it" {
  let r = wb_make_resolver([(["t"], ["id", "amount", "dept"])])
  let sl = wb_resolve_state(
    r, "from [{id = 1, amount = 9}]\nderive {amount = amount + 1}\n",
  )
  let clid = wb_cid_of(sl.frame, "amount")
  assert_true(r.columns[clid].origin is Computed(_, _))
  let bl = r.binding_for_cid(clid)
  assert_false(bl.catalog_backed)
  assert_true(bl.provenance is UserBinding)
  let st = wb_resolve_state(r, "from t\nderive {amount = amount * 2}\n")
  let cidt = wb_cid_of(st.frame, "amount")
  assert_true(r.columns[cidt].origin is Computed(_, _))
  let bt = r.binding_for_cid(cidt)
  assert_true(bt.catalog_backed)
  assert_true(bt.schema_backed)
  assert_true(bt.catalog_backed)
}

///|
test "wb: WB-5B-R2-10 old qualifier exit coexists with preserved field certainty" {
  let r = wb_make_resolver([(["t"], ["id", "amount", "dept"])])
  let st = wb_resolve_state(
    r, "from t\nloop (filter false)\nloop (filter false)\n",
  )
  let b = r.binding_for_cid(wb_cid_of(st.frame, "amount"))
  assert_true(b.schema_backed && b.catalog_backed)
  assert_true(
    r.lookup_qualified_with_schema(st.frame, st.scope, "t", "amount")
    is NotFound,
  )
  let r1 = wb_try_resolve_state(
    r, "from t\nloop (filter false)\nselect {t.amount}\n",
  )
  match r1 {
    Err(e) => assert_eq(e.code, UndefinedIdent)
    Ok(_) => fail("WB-5B-R2-10 expected t.amount undefined_ident after loop")
  }
  let r2 = wb_try_resolve_state(
    r, "from t\nloop (filter false)\nloop (filter false)\nselect {t.*}\n",
  )
  match r2 {
    Err(e) => assert_eq(e.code, UndefinedIdent)
    Ok(_) => fail("WB-5B-R2-10 expected t.* undefined_ident after double loop")
  }
}

///|
test "wb: WB-5B-R2-11 unrelated schema does not change current relation evidence" {
  let r1 = wb_make_resolver([
    (["t"], ["id", "amount", "dept"]),
    (["u"], ["k", "amount"]),
  ])
  let r2 = wb_make_resolver([
    (["t"], ["id", "amount", "dept"]),
    (["v"], ["id", "amount", "dept"]),
  ])
  let src = "from t\nloop (filter false)\n"
  let b1 = r1.binding_for_cid(
    wb_cid_of(wb_resolve_state(r1, src).frame, "amount"),
  )
  let b2 = r2.binding_for_cid(
    wb_cid_of(wb_resolve_state(r2, src).frame, "amount"),
  )
  assert_eq(b1.catalog_backed, b2.catalog_backed)
  assert_eq(b1.schema_backed, b2.schema_backed)
  assert_true(b1.catalog_backed)
  // Pure Literal is unaffected by whether unrelated t/v schemas are supplied.
  let l1 = wb_make_resolver([])
  let l2 = wb_make_resolver([
    (["t"], ["id", "amount"]),
    (["v"], ["id", "amount"]),
  ])
  let lb1 = l1.binding_for_cid(
    wb_cid_of(
      wb_resolve_state(l1, "from [{id = 1, amount = 9}]\n").frame,
      "amount",
    ),
  )
  let lb2 = l2.binding_for_cid(
    wb_cid_of(
      wb_resolve_state(l2, "from [{id = 1, amount = 9}]\n").frame,
      "amount",
    ),
  )
  assert_eq(lb1.schema_backed, lb2.schema_backed)
  assert_eq(lb1.catalog_backed, lb2.catalog_backed)
  assert_false(lb1.catalog_backed)
}

///|
test "wb: WB-5B-R2-12 explicit certainty resolves alone but re-checks new open source and branch states" {
  let r = wb_make_resolver([(["t"], ["id", "amount", "dept"])])
  let ok1 = wb_try_resolve_state(
    r, "from t\nloop (filter false)\nselect {amount}\n",
  )
  assert_true(ok1 is Ok(_))
  for n in [1, 2] {
    let mut src = "from t\n"
    for _ in 0..<n {
      src += "loop (filter false)\n"
    }
    let bad = wb_try_resolve_state(
      r,
      src + "join u (this.id == that.k)\nselect {amount}\n",
    )
    match bad {
      Err(e) => assert_eq(e.code, AmbiguousColumn)
      Ok(_) => fail("WB-5B-R2-12 expected ambiguous_column for n=\{n}")
    }
    let right = wb_try_resolve_state(
      r,
      src + "join u (this.id == that.k)\nselect {u.amount}\n",
    )
    assert_true(right is Ok(_))
  }
  // Real frame openness evidence (not inferred from PRQL `*` text):
  // 1) `u` open -> initial frame is not closed (`is_closed() == false`), output has wildcard.
  let open_lp = wb_resolve_state(r, "from u\nloop (filter false)\n")
  assert_false(open_lp.frame.is_closed())
  // 2) `select {this.*}` on CLOSED t self_ref expands to closed columns: frame is closed.
  let this_star = wb_resolve_state(
    r, "from t\nloop (filter false | select {this.*})\n",
  )
  assert_true(this_star.frame.is_closed())
}

///|
/// Batch 1B final closure white-box helpers (real PRQL through resolver paths).
fn wb_wrap_x_src() -> String {
  "let wrap = rel -> (\n  from x = rel\n  select {x.*}\n)\n\n"
}

///|
fn wb_make_resolver_policy(
  entries : Array[(Array[String], Array[String])],
  policy : SemanticPolicy,
) -> Resolver {
  let limits = @rq.CompileLimits::default()
  let schema : Map[String, Array[String]] = Map([])
  for pair in entries {
    schema.set(schema_path_key(pair.0), pair.1)
  }
  Resolver::new_with_schema_map(limits, policy, schema)
}

///|
fn wb_physical_source(
  resolver : Resolver,
  cid : Int32,
) -> (Int32, Int32, String)? {
  let mut cur = cid
  let mut hops = 0
  while hops < 16 {
    match resolver.columns[cur].origin {
      TableColumn(tid, tref, name) => return Some((tid, tref, name))
      Computed({ kind: ColumnRef(next), .. }, _) => {
        cur = next
        hops += 1
      }
      _ => return None
    }
  }
  None
}

///|
fn wb_named_cids_all(frame : Frame, name : String) -> Array[Int32] {
  let out : Array[Int32] = []
  for col in frame.columns {
    match col {
      Single(Some(n), cid, _) if n == name => out.push(cid)
      _ => ()
    }
  }
  out
}

///|
fn wb_table_sources_for(
  resolver : Resolver,
  frame : Frame,
  col_name : String,
) -> Array[(Int32, Int32)] {
  let out : Array[(Int32, Int32)] = []
  for col in frame.columns {
    match col {
      Single(Some(n), cid, _) if n == col_name =>
        match resolver.columns[cid].origin {
          TableColumn(tid, tref, _) => out.push((tid, tref))
          _ => out.push((-1, -1))
        }
      _ => ()
    }
  }
  out
}

///|
fn wb_resolve_ok_prog(resolver : Resolver, source : String) -> PipelineState {
  match wb_try_resolve_prog_state(resolver, source) {
    Ok(s) => s
    Err(e) => abort("wb expected ok program: " + e.render(source))
  }
}

///|
test "wb: WB-C01 different physical TableRefs keep distinct field identity after logical re-alias" {
  let r = wb_make_resolver([
    (["t"], ["id", "amount", "dept"]),
    (["u"], ["k", "amount"]),
  ])
  let base = wb_resolve_ok_prog(r, "from t\njoin u (t.id == u.k)\n")
  let wrapped = wb_resolve_ok_prog(
    r,
    wb_wrap_x_src() + "from t\njoin u (t.id == u.k)\nwrap\n",
  )
  let base_amounts = wb_named_cids_all(base.frame, "amount")
  let wrap_amounts = wb_named_cids_all(wrapped.frame, "amount")
  assert_eq(base_amounts.length(), 2)
  assert_eq(wrap_amounts.length(), 2)
  assert_true(wrap_amounts[0] != wrap_amounts[1])
  let base_src = wb_table_sources_for(r, base.frame, "amount")
  let wrap_src = wb_table_sources_for(r, wrapped.frame, "amount")
  assert_eq(base_src.length(), 2)
  assert_eq(wrap_src.length(), 2)
  let (_btid0, btref0) = base_src[0]
  let (_btid1, btref1) = base_src[1]
  let (wtid0, wtref0) = wrap_src[0]
  let (wtid1, wtref1) = wrap_src[1]
  assert_true(btref0 >= 0 && btref1 >= 0 && btref0 != btref1)
  assert_true(wtid0 >= 0 && wtid1 >= 0 && wtref0 != wtref1)
  for cid in wrap_amounts {
    assert_true(r.columns[cid].origin is TableColumn(_, _, "amount"))
  }
}

///|
test "wb: WB-C02 wildcard expansion keeps both amount slots named without auto-anonymization" {
  let r = wb_make_resolver([
    (["t"], ["id", "amount", "dept"]),
    (["u"], ["k", "amount"]),
  ])
  let wrapped = wb_resolve_ok_prog(
    r,
    wb_wrap_x_src() + "from t\njoin u (t.id == u.k)\nwrap\n",
  )
  assert_eq(wrapped.frame.columns.length(), 5)
  let mut named_count = 0
  for col in wrapped.frame.columns {
    match col {
      Single(Some(_), _, _) => named_count += 1
      Single(None, _, _) =>
        fail("WB-C02 wildcard expansion auto-anonymized a duplicate field")
      All(_, _, _, _) =>
        fail("WB-C02 unexpected wildcard slot after closed schema expansion")
    }
  }
  assert_eq(named_count, 5)
  for cid in wb_named_cids_all(wrapped.frame, "amount") {
    let b = r.binding_for_cid(cid)
    assert_true(b.schema_backed)
    assert_true(b.catalog_backed)
  }
}

///|
test "wb: WB-C03 expanded frame keeps two legal named amount candidates and unique fields resolve" {
  let r = wb_make_resolver([
    (["t"], ["id", "amount", "dept"]),
    (["u"], ["k", "amount"]),
  ])
  let wrapped = wb_resolve_ok_prog(
    r,
    wb_wrap_x_src() + "from t\njoin u (t.id == u.k)\nwrap\n",
  )
  assert_true(wrapped.frame.is_closed())
  assert_eq(wb_named_cids_all(wrapped.frame, "amount").length(), 2)
  assert_true(
    r.lookup_unqualified_frame(wrapped.frame, "amount") is Ambiguous(_),
  )
  match r.lookup_unqualified_frame(wrapped.frame, "id") {
    FoundSingle(cid, Some("id"), _) => assert_true(cid >= 0)
    _ => fail("WB-C03 expected unique id to resolve as single candidate")
  }
}

///|
test "wb: WB-C04 ordinary amount and x.amount share consistent ambiguity in same logical view" {
  let r = wb_make_resolver([
    (["t"], ["id", "amount", "dept"]),
    (["u"], ["k", "amount"]),
  ])
  let src_unqualified = wb_wrap_x_src() +
    "let wrap2 = rel -> (\n  from x = rel\n  select {x.*}\n  select {amount}\n)\n\nfrom t\njoin u (t.id == u.k)\nwrap2\n"
  let src_qualified = wb_wrap_x_src() +
    "let wrap2 = rel -> (\n  from x = rel\n  select {x.*}\n  select {x.amount}\n)\n\nfrom t\njoin u (t.id == u.k)\nwrap2\n"
  match wb_try_resolve_prog_state(r, src_unqualified) {
    Err(e1) => {
      assert_eq(e1.code, AmbiguousColumn)
      match wb_try_resolve_prog_state(r, src_qualified) {
        Err(e2) => {
          assert_eq(e2.code, AmbiguousColumn)
          assert_eq(e1.code, e2.code)
        }
        Ok(_) => fail("WB-C04 expected x.amount ambiguous")
      }
    }
    Ok(_) => fail("WB-C04 expected unqualified amount ambiguous")
  }
}

///|
test "wb: WB-C05 explicit alias-last still anonymizes old slot and keeps explicit source" {
  let r = wb_make_resolver([
    (["t"], ["id", "amount", "dept"]),
    (["u"], ["k", "amount"]),
  ])
  let st = wb_resolve_ok_prog(
    r, "from t\njoin u (t.id == u.k)\nselect {t.*, amount = u.amount}\n",
  )
  assert_eq(st.frame.columns.length(), 4)
  guard st.frame.columns[0] is Single(Some("id"), _, _) else {
    fail("WB-C05 expected first slot id")
  }
  guard st.frame.columns[1] is Single(None, anon_cid, _) else {
    fail("WB-C05 expected alias-last old amount slot anonymized")
  }
  guard st.frame.columns[2] is Single(Some("dept"), _, _) else {
    fail("WB-C05 expected third slot dept")
  }
  guard st.frame.columns[3] is Single(Some("amount"), explicit_cid, _) else {
    fail("WB-C05 expected final explicit amount slot")
  }
  assert_true(anon_cid != explicit_cid)
  guard r.columns[anon_cid].origin
    is Computed({ kind: ColumnRef(old_cid), .. }, Derived) else {
    fail(
      "WB-C05 expected anonymous old slot to compute from original table column",
    )
  }
  assert_true(r.columns[old_cid].origin is TableColumn(_, _, "amount"))
  match wb_physical_source(r, explicit_cid) {
    Some((_etid, _etref, ename)) => assert_eq(ename, "amount")
    None =>
      fail(
        "WB-C05 expected explicit amount to originate from a physical amount column",
      )
  }
  assert_true(explicit_cid == wb_cid_of(st.frame, "amount"))
}

///|
test "wb: WB-C06 same CID dedup behavior is preserved" {
  let r = wb_make_resolver([(["t"], ["id", "amount", "dept"])])
  let dup = wb_resolve_ok_prog(r, "from t\nselect {id, amount, id}\n")
  assert_eq(dup.frame.columns.length(), 2)
  let dup_cids = wb_frame_cids(dup.frame)
  assert_eq(dup_cids.length(), 2)
  assert_true(dup_cids[0] != dup_cids[1])
  guard dup.frame.columns[0] is Single(Some("id"), cid_id, _) else {
    fail("WB-C06 expected first dedup column id")
  }
  guard dup.frame.columns[1] is Single(Some("amount"), cid_amount, _) else {
    fail("WB-C06 expected second dedup column amount")
  }
  assert_true(r.columns[cid_id].origin is TableColumn(_, _, "id"))
  assert_true(r.columns[cid_amount].origin is TableColumn(_, _, "amount"))
  let star = wb_resolve_ok_prog(r, "from t\nselect {*, *}\n")
  assert_eq(star.frame.columns.length(), 3)
  let star_names : Array[String] = []
  for col in star.frame.columns {
    match col {
      Single(Some(n), _, _) => star_names.push(n)
      _ => fail("WB-C06 expected all named single slots after select {*, *}")
    }
  }
  assert_eq(star_names, ["id", "amount", "dept"])
  assert_true(star.frame.is_closed())
}

///|
test "wb: WB-C07 strict duplicate alias policy keeps duplicate_column diagnostics" {
  let strict = wb_make_resolver_policy(
    [(["t"], ["id", "amount", "dept"]), (["u"], ["k", "amount"])],
    { ..SemanticPolicy::default(), strict_duplicate_aliases: true, },
  )
  match wb_try_resolve_prog_state(strict, "from t\nselect {id, id}\n") {
    Err(e) => {
      assert_eq(e.code, DuplicateColumn)
      assert_true(e.message.contains("duplicate"))
    }
    Ok(_) =>
      fail("WB-C07 expected strict duplicate rejection for select {id, id}")
  }
  match
    wb_try_resolve_prog_state(
      strict,
      wb_wrap_x_src() + "from t\njoin u (t.id == u.k)\nwrap\n",
    ) {
    Err(e) => {
      assert_eq(e.code, DuplicateColumn)
      assert_true(e.message.contains("duplicate"))
    }
    Ok(_) =>
      fail(
        "WB-C07 expected strict duplicate rejection for wrapped duplicate amount",
      )
  }
  let ok_src = "from t\nselect {id, amount}\n"
  let ok_state = wb_resolve_ok_prog(strict, ok_src)
  assert_eq(ok_state.frame.columns.length(), 2)
}

///|
test "wb: WB-C08 consecutive wildcard expansion does not pollute scope or restore wrong source" {
  let r = wb_make_resolver([
    (["t"], ["id", "amount", "dept"]),
    (["u"], ["k", "amount"]),
  ])
  let prog = "let wrap = rel -> (\n  from x = rel\n  select {x.*}\n  select {x.*}\n)\n\nfrom t\njoin u (t.id == u.k)\nwrap\n"
  let st = wb_resolve_ok_prog(r, prog)
  assert_eq(st.frame.columns.length(), 5)
  let amounts = wb_named_cids_all(st.frame, "amount")
  assert_eq(amounts.length(), 2)
  assert_true(amounts[0] != amounts[1])
  let srcs = wb_table_sources_for(r, st.frame, "amount")
  assert_eq(srcs.length(), 2)
  let (tid0, tref0) = srcs[0]
  let (tid1, tref1) = srcs[1]
  assert_true(tid0 >= 0 && tid1 >= 0 && tref0 != tref1)
  assert_true(st.frame.is_closed())
  assert_true(r.lookup_unqualified_frame(st.frame, "amount") is Ambiguous(_))
  match wb_try_resolve_prog_state(r, prog + "select {amount}\n") {
    Err(e) => assert_eq(e.code, AmbiguousColumn)
    Ok(_) =>
      fail(
        "WB-C08 expected ambiguous_column after consecutive wildcard expansion",
      )
  }
  // Subsequent independent query on the same resolver must not see duplicated slots.
  let after = wb_resolve_ok_prog(r, "from t\n")
  assert_eq(after.frame.columns.length(), 3)
  assert_eq(wb_named_cids_all(after.frame, "amount").length(), 1)
}

///|
test "wb: WB-C09 explicit renamed outputs keep their real distinct value sources" {
  let r = wb_make_resolver([
    (["t"], ["id", "amount", "dept"]),
    (["u"], ["k", "amount"]),
  ])
  let st = wb_resolve_ok_prog(
    r,
    wb_wrap_x_src() +
    "from t\njoin u (t.id == u.k)\nselect {id = t.id, left_amount = t.amount, right_amount = u.amount}\nwrap\nselect {id, left_amount, right_amount}\n",
  )
  assert_eq(st.frame.columns.length(), 3)
  guard st.frame.columns[0] is Single(Some("id"), cid_id, _) else {
    fail("WB-C09 expected id")
  }
  guard st.frame.columns[1] is Single(Some("left_amount"), cid_left, _) else {
    fail("WB-C09 expected left_amount")
  }
  guard st.frame.columns[2] is Single(Some("right_amount"), cid_right, _) else {
    fail("WB-C09 expected right_amount")
  }
  guard wb_physical_source(r, cid_id) is Some((_tid_id, tref_id, name_id)) else {
    fail("WB-C09 expected id physical origin")
  }
  guard wb_physical_source(r, cid_left)
    is Some((_tid_left, tref_left, name_left)) else {
    fail("WB-C09 expected left_amount physical origin")
  }
  guard wb_physical_source(r, cid_right)
    is Some((_tid_right, tref_right, name_right)) else {
    fail("WB-C09 expected right_amount physical origin")
  }
  assert_eq(name_id, "id")
  assert_eq(name_left, "amount")
  assert_eq(name_right, "amount")
  assert_true(tref_id >= 0 && tref_left >= 0 && tref_right >= 0)
  assert_true(tref_left != tref_right)
  assert_true(cid_left != cid_right)
}

///|
test "wb: WB-C10 LET export and relation-function export agree on duplicate candidate counts" {
  let r = wb_make_resolver([
    (["t"], ["id", "amount", "dept"]),
    (["u"], ["k", "amount"]),
  ])
  let fn_prog = wb_wrap_x_src() + "from t\njoin u (t.id == u.k)\nwrap\n"
  let let_prog = "let q = (\n  from t\n  join u (t.id == u.k)\n)\n\nfrom x = q\nselect {x.*}\n"
  let fn_state = wb_resolve_ok_prog(r, fn_prog)
  let let_state = wb_resolve_ok_prog(r, let_prog)
  let fn_amounts = wb_named_cids_all(fn_state.frame, "amount")
  let let_amounts = wb_named_cids_all(let_state.frame, "amount")
  assert_eq(fn_amounts.length(), let_amounts.length())
  assert_eq(fn_amounts.length(), 2)
  assert_eq(let_amounts.length(), 2)
  assert_true(fn_amounts[0] != fn_amounts[1])
  assert_true(let_amounts[0] != let_amounts[1])
  assert_true(
    r.lookup_unqualified_frame(fn_state.frame, "amount") is Ambiguous(_),
  )
  assert_true(
    r.lookup_unqualified_frame(let_state.frame, "amount") is Ambiguous(_),
  )
  assert_true(fn_state.frame.is_closed())
  assert_true(let_state.frame.is_closed())
  match wb_try_resolve_prog_state(r, fn_prog + "select {amount}\n") {
    Err(e) => assert_eq(e.code, AmbiguousColumn)
    Ok(_) => fail("WB-C10 function export expected ambiguous_column for amount")
  }
  match wb_try_resolve_prog_state(r, let_prog + "select {amount}\n") {
    Err(e) => assert_eq(e.code, AmbiguousColumn)
    Ok(_) => fail("WB-C10 LET export expected ambiguous_column for amount")
  }
}
