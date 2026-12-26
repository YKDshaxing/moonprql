///|
fn schema_catalog(
  tables : Array[(Array[String], Array[String])],
) -> @semantic.SchemaCatalog {
  let entries : Array[@semantic.TableSchema] = []
  for entry in tables {
    let (path, columns) = entry
    entries.push(@semantic.TableSchema::new(path, columns))
  }
  @semantic.SchemaCatalog::new(entries)
}

///|
fn expect_schema_invalid(
  catalog : @semantic.SchemaCatalog,
  expected_fragment : String,
) -> Unit raise {
  match catalog.validate() {
    Ok(_) => fail("expected invalid schema containing: " + expected_fragment)
    Err(e) => {
      assert_eq(e.code_str(), "invalid_schema")
      assert_true(e.message.contains(expected_fragment))
    }
  }
}

///|
test "schema catalog validation accepts well-formed catalogs" {
  assert_eq(@semantic.SchemaCatalog::empty().validate(), Ok(()))
  let valid = schema_catalog([
    (["t"], ["id", "amount", "dept"]),
    (["shop", "orders"], ["id", "qty"]),
    (["shop.orders"], ["id", "price"]),
    (["special"], ["_expr_0", "_mp_expr_0", "_mp_expr_0:1", "price:usd", " "]),
  ])
  assert_eq(valid.validate(), Ok(()))
  // Whitespace-only identifiers are valid, non-trimmed identifiers.
  let blank = schema_catalog([(["t"], [" "])])
  assert_eq(blank.validate(), Ok(()))
}

///|
test "schema catalog validation rejects structural violations" {
  expect_schema_invalid(
    schema_catalog([([], ["id"])]),
    "path must not be empty",
  )
  expect_schema_invalid(
    schema_catalog([(["shop", ""], ["id"])]),
    "path segment at index 1 must not be empty",
  )
  expect_schema_invalid(
    schema_catalog([(["t"], [])]),
    "must declare at least one column",
  )
  expect_schema_invalid(
    schema_catalog([(["t"], ["id", ""])]),
    "column name at index 1",
  )
  expect_schema_invalid(
    schema_catalog([(["t"], ["id", "id"])]),
    "duplicate schema column name",
  )
  expect_schema_invalid(
    schema_catalog([(["t"], ["id"]), (["t"], ["amount"])]),
    "duplicate schema table path",
  )
  expect_schema_invalid(
    schema_catalog([(["t"], ["a\tb"])]),
    "illegal control character",
  )
  expect_schema_invalid(
    schema_catalog([(["a\nb"], ["id"])]),
    "illegal control character",
  )
  expect_schema_invalid(
    schema_catalog([(["t"], ["id"]), (["t"], ["id"])]),
    "duplicate schema table path",
  )
}

///|
test "schema catalog validation enforces resource limits" {
  let tables : Array[(Array[String], Array[String])] = []
  for i in 0..<4 {
    tables.push((["t" + i.to_string()], ["id"]))
  }
  let catalog = schema_catalog(tables)
  let limits : @semantic.SchemaLimits = {
    ..@semantic.SchemaLimits::default(),
    max_tables: 3,
  }
  assert_true(catalog.validate_with_limits(limits) is Err(_))
  match catalog.validate_with_limits(limits) {
    Ok(_) => fail("expected max_tables rejection")
    Err(e) => assert_true(e.message.contains("too many tables"))
  }

  let wide = schema_catalog([(["t"], ["c0", "c1", "c2", "c3"])])
  let wide_limits : @semantic.SchemaLimits = {
    ..@semantic.SchemaLimits::default(),
    max_columns_per_table: 3,
  }
  match wide.validate_with_limits(wide_limits) {
    Ok(_) => fail("expected max_columns_per_table rejection")
    Err(e) => assert_true(e.message.contains("too many columns"))
  }

  let two = schema_catalog([(["a"], ["x", "y"]), (["b"], ["z"])])
  let total_limits : @semantic.SchemaLimits = {
    ..@semantic.SchemaLimits::default(),
    max_total_columns: 2,
  }
  match two.validate_with_limits(total_limits) {
    Ok(_) => fail("expected max_total_columns rejection")
    Err(e) => assert_true(e.message.contains("too many total columns"))
  }

  let long_name = schema_catalog([(["t"], ["abcdef"])])
  let ident_limits : @semantic.SchemaLimits = {
    ..@semantic.SchemaLimits::default(),
    max_identifier_bytes: 5,
  }
  match long_name.validate_with_limits(ident_limits) {
    Ok(_) => fail("expected identifier byte limit rejection")
    Err(e) => assert_true(e.message.contains("exceeds identifier byte limit"))
  }

  let size_limits : @semantic.SchemaLimits = {
    ..@semantic.SchemaLimits::default(),
    max_total_bytes: 4,
  }
  match two.validate_with_limits(size_limits) {
    Ok(_) => fail("expected total size rejection")
    Err(e) => assert_true(e.message.contains("exceeds total size limit"))
  }

  // Multi-byte identifiers are measured in UTF-8 bytes, not characters.
  let utf8 = schema_catalog([(["t"], ["数据"])])
  let tight_bytes : @semantic.SchemaLimits = {
    ..@semantic.SchemaLimits::default(),
    max_identifier_bytes: 5,
  }
  match utf8.validate_with_limits(tight_bytes) {
    Ok(_) => fail("expected UTF-8 byte limit rejection")
    Err(e) => assert_true(e.message.contains("exceeds identifier byte limit"))
  }
}

///|
test "schema catalog JSON parsing is strict and validated" {
  guard @semantic.SchemaCatalog::from_json(
      "{\"tables\":[{\"path\":[\"shop\",\"orders\"],\"columns\":[\"id\",\"amount\"]}]}",
    )
    is Ok(cat) else {
    fail("expected valid schema JSON")
  }
  assert_eq(cat.tables.length(), 1)
  assert_eq(cat.tables[0].path, ["shop", "orders"])
  assert_eq(cat.tables[0].columns, ["id", "amount"])

  for
    bad in [
      "", "{", "{}", "[]", "{\"tables\":{}}", "{\"tables\":[],\"extra\":1}", "{\"tables\":[{\"path\":[\"t\"]}]}",
      "{\"tables\":[{\"columns\":[\"id\"]}]}", "{\"tables\":[{\"path\":[],\"columns\":[\"id\"]}]}",
      "{\"tables\":[{\"path\":[\"t\"],\"columns\":[]}]}", "{\"tables\":[{\"path\":[\"t\"],\"columns\":[\"id\"],\"extra\":1}]}",
      "{\"tables\":[{\"path\":[\"t\"],\"columns\":[\"id\",\"id\"]}]}", "{\"tables\":[{\"path\":[\"t\"],\"columns\":[\"id\"]},{\"path\":[\"t\"],\"columns\":[\"amount\"]}]}",
      "{\"tables\":[{\"path\":[\"t\"],\"columns\":[1]}]}", "{\"tables\":[{\"path\":[1],\"columns\":[\"id\"]}]}",
    ] {
    match @semantic.SchemaCatalog::from_json(bad) {
      Ok(_) => fail("expected invalid schema JSON rejection: " + bad)
      Err(e) => assert_eq(e.code_str(), "invalid_schema")
    }
  }
}

///|
test "schema-aware resolution closes listed tables and keeps others open" {
  let cat = schema_catalog([
    (["t"], ["id", "amount", "dept"]),
    (["shop.orders"], ["id", "price"]),
  ])

  // Closed table expands `*` in declared schema order.
  guard @semantic.resolve_with_schema("from t\nselect {*}\n", cat) is Ok(q) else {
    fail("expected closed wildcard resolution")
  }
  assert_eq(q.relation.columns, [
    Single(Some("id")),
    Single(Some("amount")),
    Single(Some("dept")),
  ])

  // Unknown column on a closed table is undefined, never wildcard fallback.
  match @semantic.resolve_with_schema("from t\nselect {ghost}\n", cat) {
    Ok(_) => fail("closed table must reject unknown column")
    Err(e) => assert_eq(e.code, @semantic.UndefinedIdent)
  }

  // Unlisted table keeps OPEN wildcard behavior.
  guard @semantic.resolve_with_schema("from u\nselect {anything}\n", cat)
    is Ok(q2) else {
    fail("unlisted table must remain open")
  }
  assert_eq(q2.relation.columns[0], Single(Some("anything")))

  // Structured paths keep ["shop","orders"] distinct from ["shop.orders"].
  guard @semantic.resolve_with_schema(
      "from `shop.orders`\nselect {price}\n", cat,
    )
    is Ok(_) else {
    fail("single-segment dotted path must be closed by its own entry")
  }
  match
    @semantic.resolve_with_schema("from `shop.orders`\nselect {qty}\n", cat) {
    Ok(_) => fail("closed single-segment table must reject unknown column")
    Err(e) => assert_eq(e.code, @semantic.UndefinedIdent)
  }
  guard @semantic.resolve_with_schema(
      "from shop.orders\nselect {anything}\n", cat,
    )
    is Ok(_) else {
    fail("multi-segment path not listed must remain open")
  }

  // Empty catalog behaves like schema-free resolution.
  guard @semantic.resolve_with_schema(
      "from t\nselect {any_col}\n",
      @semantic.SchemaCatalog::empty(),
    )
    is Ok(_) else {
    fail("empty catalog must preserve open wildcard behavior")
  }
}

///|
test "schema-aware overwrite keeps qualified old source until explicit projection" {
  let cat = schema_catalog([(["t"], ["id", "amount", "dept"])])
  let src = "from t\nderive {amount = amount * 2}\nselect {old = t.amount, new = amount}\n"
  guard @semantic.resolve_with_schema(src, cat) is Ok(q) else {
    fail("expected qualified old source resolution")
  }
  assert_eq(q.relation.columns, [Single(Some("old")), Single(Some("new"))])

  // After an explicit projection, the original source column is out of scope.
  let diag = "from t\nselect {id, amount}\nderive {amount = amount * 2}\nselect {old = t.amount, new = amount}\n"
  match @semantic.resolve_with_schema(diag, cat) {
    Ok(_) => fail("explicit projection must narrow qualified source scope")
    Err(e) => assert_eq(e.code, @semantic.UndefinedIdent)
  }
}

///|
test "schema-aware self-join uses distinct table refs per alias" {
  let cat = schema_catalog([(["t"], ["id", "amount"])])
  guard @semantic.resolve_with_schema(
      "from a=t\njoin b=t (a.id == b.id)\nselect {a.amount, b.amount}\n", cat,
    )
    is Ok(q) else {
    fail("expected self-join resolution")
  }
  assert_eq(q.relation.columns.length(), 2)
  let tids : Array[Int32] = []
  let refs : Array[Int32] = []
  // Collect origin table_id/table_ref_id from output columns.
  match q.relation.kind {
    Pipeline(trs) =>
      match trs.last() {
        Some(Select(cids)) =>
          for cid in cids {
            match q.columns[cid].origin {
              TableColumn(tid, tref, _) => {
                tids.push(tid)
                refs.push(tref)
              }
              Computed(_, _) => fail("expected direct table column origin")
              _ => fail("unexpected column origin")
            }
          }
        _ => fail("expected terminal Select transform")
      }
    _ => fail("expected pipeline relation")
  }
  // Self-join shares the physical table declaration but allocates distinct refs.
  assert_eq(tids.length(), 2)
  assert_eq(tids[0], tids[1])
  assert_true(refs.length() == 2 && refs[0] != refs[1])
}

///|
fn schema_repeat(text : String, count : Int32) -> String {
  if count <= 0 {
    ""
  } else {
    text + schema_repeat(text, count - 1)
  }
}

///|
fn schema_ok_resolve(
  source : String,
  catalog : @semantic.SchemaCatalog,
) -> @rq.Query raise {
  match @semantic.resolve_with_schema(source, catalog) {
    Ok(q) => q
    Err(e) => fail("expected schema resolve success, got:/n" + e.render(source))
  }
}

///|
fn expect_schema_resolve_err(
  source : String,
  catalog : @semantic.SchemaCatalog,
  expected : @semantic.SemanticErrorCode,
) -> Unit raise {
  match @semantic.resolve_with_schema(source, catalog) {
    Ok(_) => fail("expected \{expected.as_str()} for:/n" + source)
    Err(e) => assert_eq(e.code, expected)
  }
}

///|
test "schema JSON rejects duplicate object members strictly" {
  let cases : Array[(String, String)] = [
    ("{\"tables\":[],\"tables\":[]}", "duplicate key `tables`"),
    (
      "{\"tables\":[{\"path\":[\"t\"],\"columns\":[\"id\"]}],\"tables\":[{\"path\":[\"t\"],\"columns\":[\"id\"]}]}",
      "duplicate key `tables`",
    ),
    (
      "{\"tables\":[{\"path\":[\"t\"],\"columns\":[\"id\"]}],\"tables\":[]}", "duplicate key `tables`",
    ),
    (
      "{\"tables\":[{\"path\":[\"t\"],\"path\":[\"u\"],\"columns\":[\"id\"]}]}",
      "duplicate key `path`",
    ),
    (
      "{\"tables\":[{\"path\":[\"t\"],\"columns\":[\"id\"],\"columns\":[\"amount\"]}]}",
      "duplicate key `columns`",
    ),
    ("{\"\\u0074ables\":[],\"tables\":[]}", "duplicate key `tables`"),
    (
      "{\"tables\":[{\"path\":[\"t\"],\"columns\":[\"id\"],\"col\\u0075mns\":[\"amount\"]}]}",
      "duplicate key `columns`",
    ),
    (
      "{\"tables\":[{\"columns\":[\"id\"],\"path\":[\"t\"],\"columns\":[\"amount\"]}]}",
      "duplicate key `columns`",
    ),
    (
      "{\"tables\":[{\"path\":[\"t\"],\"columns\":[\"a\\\"b\"]}],\"tables\":[]}",
      "duplicate key `tables`",
    ),
    (
      "{\"tables\":" + schema_repeat("[", 70) + schema_repeat("]", 70) + "}",
      "nesting depth",
    ),
  ]
  for case in cases {
    let (raw, needle) = case
    match @semantic.SchemaCatalog::from_json(raw) {
      Ok(_) => fail("expected duplicate-key / limit rejection: " + raw)
      Err(e) => {
        assert_eq(e.code_str(), "invalid_schema")
        assert_true(e.message.contains(needle))
      }
    }
  }
  // Duplicate keys are rejected before @json.parse can silently overwrite them,
  // even when the resulting object would still be structurally valid.
  match
    @semantic.SchemaCatalog::from_json(
      "{\"tables\":[],\"tables\":[{\"path\":[\"t\"],\"columns\":[\"id\"]}]}",
    ) {
    Ok(_) => fail("duplicate tables with valid last value must be rejected")
    Err(e) => assert_true(e.message.contains("duplicate key `tables`"))
  }
}

///|
test "schema JSON accepts escaped names and arbitrary member order" {
  guard @semantic.SchemaCatalog::from_json(
      "{\"tables\":[{\"columns\":[\"id\",\"tables\",\"columns\",\"path\",\"a\\\"b\",\"c\\\\d\"],\"path\":[\"t\"]}]}",
    )
    is Ok(cat) else {
    fail("expected keyword-like and escaped column names to parse")
  }
  assert_eq(cat.tables.length(), 1)
  assert_eq(cat.tables[0].path, ["t"])
  assert_eq(cat.tables[0].columns, [
    "id", "tables", "columns", "path", "a\"b", "c\\d",
  ])

  guard @semantic.SchemaCatalog::from_json(
      "{\"tables\":[{\"path\":[\"\\u0074\"],\"columns\":[\"id\",\"\\u0061mount\"]}]}",
    )
    is Ok(escaped) else {
    fail("expected valid Unicode escapes to decode")
  }
  assert_eq(escaped.tables[0].path, ["t"])
  assert_eq(escaped.tables[0].columns, ["id", "amount"])

  guard @semantic.SchemaCatalog::from_json("{\"tables\":[]}") is Ok(empty_cat) else {
    fail("expected empty catalog to parse")
  }
  assert_eq(empty_cat.tables.length(), 0)

  guard @semantic.SchemaCatalog::from_json(
      "{\"tables\":[{\"path\":[\"t\"],\"columns\":[\" \"]},{\"path\":[\"shop\",\"orders\"],\"columns\":[\"id\"]}]}",
    )
    is Ok(multi) else {
    fail("expected multi-table catalog with whitespace column to parse")
  }
  assert_eq(multi.tables.length(), 2)
  assert_eq(multi.tables[0].columns, [" "])
}

///|
test "schema-aware staged derive reads stage-entry columns within one tuple" {
  let cat = schema_catalog([(["t"], ["id", "amount", "dept"])])
  let q = schema_ok_resolve(
    "from t\nderive {amount = amount * 2}\nderive {amount = 100, other = amount + 1}\nselect {id, amount, other}\n",
    cat,
  )
  guard q.relation.kind is Pipeline(trs) &&
    trs.last() is Some(Select([_, amount_cid, other_cid])) else {
    fail("expected final select of id, amount, other")
  }
  guard q.columns[amount_cid].origin
    is Computed({ kind: Literal(Int("100")), .. }, Derived) else {
    fail("expected new amount to be the literal 100")
  }
  let mut stage_cid = -1
  for col in q.columns {
    if col.origin
      is Computed(
        {
          kind: Binary(
            Mul,
            { kind: ColumnRef(src), .. },
            { kind: Literal(Int("2")), .. },
          ),
          ..
        },
        Derived,
      ) &&
      q.columns[src].origin is TableColumn(_, _, "amount") {
      stage_cid = col.id
    }
  }
  assert_true(stage_cid >= 0)
  assert_true(stage_cid != amount_cid)
  guard q.columns[other_cid].origin
    is Computed(
      { kind: Binary(Add, { kind: ColumnRef(ref_cid), .. }, _), .. },
      Derived,
    ) else {
    fail("expected other to be amount + 1")
  }
  assert_eq(ref_cid, stage_cid)

  // Within one derive tuple, a later RHS sees a brand-new local alias.
  let chained = schema_ok_resolve(
    "from t\nderive {a = amount + 1, b = a * 2}\nselect {id, b}\n", cat,
  )
  guard chained.relation.kind is Pipeline(trs2) &&
    trs2.last() is Some(Select([_, b_cid])) else {
    fail("expected final select of id, b")
  }
  guard chained.columns[b_cid].origin
    is Computed(
      { kind: Binary(Mul, { kind: ColumnRef(a_cid), .. }, _), .. },
      Derived,
    ) else {
    fail("expected b = a * 2 to reference the local alias a")
  }
  assert_true(a_cid != b_cid)
  guard chained.columns[a_cid].origin
    is Computed(
      { kind: Binary(Add, { kind: ColumnRef(input_amount), .. }, _), .. },
      Derived,
    ) else {
    fail("expected a to be amount + 1")
  }
  assert_true(
    chained.columns[input_amount].origin is TableColumn(_, _, "amount"),
  )
}

///|
test "schema-aware JOIN adjudicates unqualified columns across partial schemas" {
  let t_only = schema_catalog([(["t"], ["id", "amount", "dept"])])
  let u_only = schema_catalog([(["u"], ["k", "amount"])])
  let both = schema_catalog([
    (["t"], ["id", "amount", "dept"]),
    (["u"], ["k", "amount"]),
  ])
  let join_src = "from t\njoin u (t.id == u.k)\nselect {amount}\n"
  for cat in [t_only, u_only, both, @semantic.SchemaCatalog::empty()] {
    expect_schema_resolve_err(join_src, cat, AmbiguousColumn)
  }
  // Qualified access stays legal and binds to the requested table.
  let qt = schema_ok_resolve(
    "from t\njoin u (t.id == u.k)\nselect {t.amount}\n", t_only,
  )
  guard qt.relation.kind is Pipeline(trs) && trs.last() is Some(Select([cid])) else {
    fail("expected qualified t.amount selection")
  }
  assert_true(qt.columns[cid].origin is TableColumn(_, _, "amount"))
  let qu = schema_ok_resolve(
    "from t\njoin u (t.id == u.k)\nselect {u.amount}\n", u_only,
  )
  guard qu.relation.kind is Pipeline(trs2) &&
    trs2.last() is Some(Select([cid2])) else {
    fail("expected qualified u.amount selection")
  }
  assert_true(qu.columns[cid2].origin is TableColumn(_, _, "amount"))

  // A CLOSED side that explicitly excludes the column resolves to the OPEN side.
  // t is CLOSED and does not declare amount; u stays OPEN (not listed).
  let t_closed_no_amount = schema_catalog([(["t"], ["id", "dept"])])
  let resolved_u = schema_ok_resolve(join_src, t_closed_no_amount)
  guard resolved_u.relation.kind is Pipeline(trs3) &&
    trs3.last() is Some(Select([amount_cid])) else {
    fail("expected unique wildcard resolution for u.amount")
  }
  let mut amount_decl = -1
  match resolved_u.columns[amount_cid].origin {
    TableColumn(tid, _, "amount") => amount_decl = tid
    _ => fail("expected u.amount to resolve to a table column")
  }
  // The declaration must be u, not t.
  let mut decl_name : String? = None
  for td in resolved_u.tables {
    if td.id == amount_decl {
      decl_name = td.name
    }
  }
  assert_eq(decl_name, Some("u"))

  let t_has_amount_u_closed = schema_catalog([
    (["t"], ["id", "amount", "dept"]),
    (["u"], ["k"]),
  ])
  let resolved_t = schema_ok_resolve(join_src, t_has_amount_u_closed)
  guard resolved_t.relation.kind is Pipeline(trs4) &&
    trs4.last() is Some(Select([amount_cid2])) else {
    fail("expected single known candidate for t.amount")
  }
  let mut decl_tid = -1
  match resolved_t.columns[amount_cid2].origin {
    TableColumn(tid, _, "amount") => decl_tid = tid
    _ => fail("expected t.amount to resolve to a table column")
  }
  let mut decl_t_name : String? = None
  for td in resolved_t.tables {
    if td.id == decl_tid {
      decl_t_name = td.name
    }
  }
  assert_eq(decl_t_name, Some("t"))

  // Explicit derivation after the JOIN is not misreported as ambiguous.
  let explicit = schema_ok_resolve(
    "from t\njoin u (t.id == u.k)\nderive {chosen = t.amount}\nselect {chosen}\n",
    t_only,
  )
  guard explicit.relation.kind is Pipeline(trs5) &&
    trs5.last() is Some(Select([chosen])) else {
    fail("expected explicit post-JOIN alias to resolve")
  }
  guard explicit.columns[chosen].origin
    is Computed({ kind: ColumnRef(source_cid), .. }, Derived) else {
    fail("expected chosen to be a derived column reference")
  }
  assert_true(
    explicit.columns[source_cid].origin is TableColumn(_, _, "amount"),
  )

  // A field introduced before the JOIN is part of the left output and its
  // unqualified binding after the JOIN is ambiguous when the right side is open.
  expect_schema_resolve_err(
    "from t\nderive {pre = t.amount + 0}\njoin u (t.id == u.k)\nselect {pre}\n",
    t_only,
    AmbiguousColumn,
  )
  let pre_both = schema_ok_resolve(
    "from t\nderive {pre = t.amount + 0}\njoin u (t.id == u.k)\nselect {pre}\n",
    both,
  )
  assert_true(pre_both.relation.kind is Pipeline(_))

  // Let re-instantiation preserves known-closed source information.
  expect_schema_resolve_err(
    "let q = (from t)\nfrom q\njoin u (q.id == u.k)\nselect {amount}\n",
    t_only,
    AmbiguousColumn,
  )
}
