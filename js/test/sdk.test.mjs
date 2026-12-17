import test from "node:test";
import assert from "node:assert/strict";
import {
  MoonprqlError,
  info,
  compile,
  compileAllDialects,
  parse,
  resolve,
  format,
  lineage,
  inspectPlan,
} from "../index.mjs";

test("info() exposes 13 dialects, 8 ceilings, default policies, and 12 presets", () => {
  const meta = info();
  assert.equal(meta.dialects.length, 13);
  assert.equal(meta.presets.length, 12);
  assert.equal(meta.limits_ceiling.max_source_bytes, 2097152);
  assert.equal(meta.limits_ceiling.max_tokens, 1000000);
  assert.equal(meta.limits_ceiling.max_output_bytes, 16777216);
  assert.deepEqual(meta.policies_default, {
    semantic: {
      strict_duplicate_aliases: false,
      strict_return_types: false,
      first_last_explicit_frames: false,
    },
    sql: {
      reject_format_specifiers: false,
      sqlite_profile: "math",
      intersect_mode: "upstream",
    },
  });
});

test("compile(), inspectPlan(), parse(), resolve(), and format() work end-to-end", () => {
  const src = "from employees | take 10 | filter salary > 100 | select { id, name }";
  const sql = compile(src, { target: "sql.postgres", signature_comment: false });
  assert.ok(sql.includes("WITH table_0 AS"));
  assert.ok(sql.includes("LIMIT 10"));

  const plan = inspectPlan(src, { target: "sql.postgres", signature_comment: false });
  assert.equal(plan.dialect, "sql.postgres");
  assert.equal(plan.ctes.length, 1);
  assert.equal(plan.full_sql, sql);

  const ast = parse("from t | select { x = unknown_fn 1 }");
  assert.equal(ast.kind, "program");

  const rq = resolve("from (read_parquet \"a.parquet\") | select { id }");
  assert.equal(rq.kind, "query");

  const fmt1 = format("from   employees | select { id , name }");
  assert.equal(format(fmt1), fmt1);
});

test("all 6 compiler policies work with zero cross-call leakage", () => {
  // 1. strict_duplicate_aliases
  assert.ok(compile("from t | select { z = a, z = b }").includes("SELECT"));
  assert.throws(
    () =>
      compile("from t | select { z = a, z = b }", {
        semantic_policy: { strict_duplicate_aliases: true },
      }),
    (err) => err instanceof MoonprqlError && err.stage === "resolve" && err.code === "duplicate_column"
  );
  // No leakage on subsequent default call
  assert.ok(compile("from t | select { z = a, z = b }").includes("SELECT"));

  // 2. strict_return_types
  assert.throws(
    () =>
      resolve('let f = x <int> -> <int> "bad"\nfrom t | select { v = f id }', {
        semantic_policy: { strict_return_types: true },
      }),
    (err) => err instanceof MoonprqlError && err.stage === "resolve" && err.code === "invalid_argument"
  );

  // 3. first_last_explicit_frames
  const flSrc = "from t | group g (sort id | window rows:-2..0 (derive { f = first val })) | select { f }";
  assert.ok(!compile(flSrc, { target: "sql.sqlite" }).includes("ROWS BETWEEN"));
  assert.ok(
    compile(flSrc, {
      target: "sql.sqlite",
      semantic_policy: { first_last_explicit_frames: true },
    }).includes("ROWS BETWEEN 2 PRECEDING")
  );

  // 4. reject_format_specifiers
  assert.throws(
    () =>
      compile('from t | select { x = s"{id:04d}" }', {
        sql_policy: { reject_format_specifiers: true },
      }),
    (err) => err instanceof MoonprqlError && err.stage === "sql" && err.code === "unsupported_feature"
  );

  // 5. sqlite_profile
  const cmp = compileAllDialects("from t | select { x = math.floor amt }", {
    sql_policy: { sqlite_profile: "minimal" },
  });
  assert.equal(cmp.results.length, 13);
  assert.equal(cmp.results.find((r) => r.dialect === "sql.sqlite").ok, false);
  assert.equal(cmp.results.find((r) => r.dialect === "sql.postgres").ok, true);

  // 6. intersect_mode
  const bagSql = compile("from a | select { id } | intersect (from b | select { id })", {
    target: "sql.sqlite",
    sql_policy: { intersect_mode: "bag-all" },
  });
  assert.ok(bagSql.includes("AS MATERIALIZED"));
});

test("lineage() standard and detailed mode (D6 URI redaction & D7 live rank window dep)", () => {
  const src = [
    'from (read_csv "https://alice:secret@lake.example.com/data.csv?token=t123&env=prod")',
    "sort id",
    'derive { r = rank (lag 1 (s"ABS({x})")) }',
    "select { id, r }",
  ].join("\n");

  const stdLin = lineage(src);
  assert.equal(stdLin.kind, "query_lineage");

  const detLin = lineage(src, { detailed: true });
  assert.equal(detLin.kind, "detailed_lineage");
  assert.deepEqual(detLin.lineage, stdLin);
  // Both detailed_lineage and detailedLineage aliases match `detailed: true`
  assert.deepEqual(lineage(src, { detailed_lineage: true }), detLin);
  assert.deepEqual(lineage(src, { detailedLineage: true }), detLin);
  assert.deepEqual(lineage(src, { detailed_lineage: false }), stdLin);
  assert.deepEqual(lineage(src, { detailedLineage: false }), stdLin);
  assert.throws(
    () => lineage(src, { detailed: true, detailedLineage: true }),
    (err) => err instanceof MoonprqlError && err.stage === "options" && err.code === "invalid_options"
  );
  // target: null respects header/default target; invalid dialect string still raises MoonprqlError
  assert.ok(compile("from t | select { id }", { target: null }).includes("SELECT"));
  assert.throws(
    () => compile("from t | select { id }", { target: "sql.nonexistent" }),
    (err) => err instanceof MoonprqlError && err.code === "unsupported_dialect"
  );
  assert.equal(detLin.file_sources.length, 1);
  assert.equal(detLin.file_sources[0].path, "https://***@lake.example.com/data.csv?token=***&env=prod");
  assert.equal(detLin.file_sources[0].credentials_redacted, true);
  assert.equal(detLin.file_sources[0].columns_known, false);
  assert.equal(detLin.file_sources[0].is_opaque, false);
  assert.equal(detLin.execution_dependencies.length, 1);
  assert.equal(detLin.has_opaque_execution_dependency, true);

  const detRaw = lineage(src, { detailed: true, redact_credentials: false });
  assert.equal(detRaw.file_sources[0].credentials_redacted, false);
  assert.ok(detRaw.file_sources[0].path.includes("alice:secret"));

  // Percent-encoded query param & GCS/OSS/COS signed URL redaction vs redact_credentials=false
  const cloudSrc = 'from (read_csv "https://example.test/a.csv?%61ccess_token=fixture&X-Goog-Signature=fixture&X-Oss-Credential=fixture&x-cos-security-token=fixture") | select { id }';
  const detCloud = lineage(cloudSrc, { detailed: true });
  assert.equal(detCloud.file_sources[0].credentials_redacted, true);
  assert.equal(
    detCloud.file_sources[0].path,
    "https://example.test/a.csv?%61ccess_token=***&X-Goog-Signature=***&X-Oss-Credential=***&x-cos-security-token=***"
  );
  assert.ok(!detCloud.file_sources[0].path.includes("fixture"));
  const detCloudRaw = lineage(cloudSrc, { detailed: true, redact_credentials: false });
  assert.equal(detCloudRaw.file_sources[0].credentials_redacted, false);
  assert.ok(detCloudRaw.file_sources[0].path.includes("X-Oss-Credential=fixture"));
  assert.ok(detCloudRaw.file_sources[0].path.includes("x-cos-security-token=fixture"));

  // Fragment `?`, nested `;` userinfo, and mixed-encoded nested URI redaction + opt-out preservation
  for (const [uri, secret] of [
    ["https://h/f#access_token=SECRET1&next=https://a/?x=1", "SECRET1"],
    ["https://h/f#token=SECRET2?x=1", "SECRET2"],
    ["https://h/f?url=https://user:pass;word@host/path", "pass;word"],
    ["https://h/f?url=https://host/path%3Ftoken%3DSECRET3", "SECRET3"],
    ["https://h/f?url=https%3A%2F%2Fhost%2Fpath%253Ftoken%253DSECRET4", "SECRET4"],
    ["https://h/f?next=https://u:123;x=SECRET5@host/path", "SECRET5"],
    ["https://h/f?next=https%3A%2F%2Fuser%3ASECRET6;word%40host%2Fpath", "SECRET6"],
    ["https://h/f?next=x=r?x=r?x=r?x=r?x=r?x=r?x=r?x=r?x=r?x=r?token=SECRET7", "SECRET7"],
    ["https://h/f?url=https://a.com&token=HEAD8@SECRET8/path", "SECRET8"],
    ["https://h/f?url=https://a.com&token=HEAD9@SECRET9", "SECRET9"],
    ["https://h/f?url=https://a.com&access_token=HEAD10@SECRET10/p", "SECRET10"],
    ["https://h/f?url=https://a.com&password=HEAD11@SECRET11/p", "SECRET11"],
    ["https://h/f?url=https://u:PASS12&token=HEAD12@SECRET12/path", "SECRET12"],
    ["https://h/f?next=https://u:SECRET13;w%2Fx@host/p", "SECRET13"],
    ["https://h/f?next=https://u:SECRET14;w%3Fx@host/p", "SECRET14"],
    ["https://h/f?next=https://u:SECRET15;w%23x@host/p", "SECRET15"],
    ["https://h/f?next=https%3A%2F%2Fu%3ASECRET16;w%252Fx%40host%2Fp", "SECRET16"],
    ["https://h/f?https://user:SECRET17@host/path?x=1", "SECRET17"],
    ["https://h/f?https://user:SECRET18;word@host/path", "SECRET18"],
    ["https://h/f#https://user:SECRET19@host/path?x=1", "SECRET19"],
    ["https://h/f#token%3DSECRET20?env=prod", "SECRET20"],
    ["https://h/f?token%3DSECRET21?env=prod", "SECRET21"],
    ["https://h/f?route%3Ftoken=SECRET22", "SECRET22"],
    ["https://h/f#route%3Ftoken=SECRET23", "SECRET23"],
    ["https://h/f?route%23token=SECRET24", "SECRET24"],
    ["https://h/f?a%26token=SECRET25", "SECRET25"],
    ["https://h/f?token=https://secret26.example/p", "secret26.example"],
    ["https://h/f?token%3Dhttps://secret27.example/p", "secret27.example"],
    ["https://h/f#token%3Dhttps://secret28.example/p?env=prod", "secret28.example"],
    ["https://h/f?route%3Ftoken=https://secret29.example/p", "secret29.example"],
    ["https://h/f?a%26token=https://secret30.example/p", "secret30.example"],
    ["https://h/f?next=https://host/p%26token=https://secret31.example/p", "secret31.example"],
  ]) {
    const q = `from (read_parquet "${uri}") | select { id }`;
    const red = lineage(q, { detailed: true });
    assert.equal(red.file_sources[0].credentials_redacted, true, uri);
    assert.ok(!red.file_sources[0].path.includes(secret), uri);
    const raw = lineage(q, { detailed: true, redact_credentials: false });
    assert.equal(raw.file_sources[0].credentials_redacted, false, uri);
    assert.equal(raw.file_sources[0].path, uri);
  }
  // Verify sensitive param prefix AND suffix are both completely removed after nested URI
  for (const [uri, head, tail] of [
    ["https://h/f?url=https://a.com&token=HEAD_A@TAIL_A/path", "HEAD_A", "TAIL_A"],
    ["https://h/f?url=https://u:PASS_B&token=HEAD_B@TAIL_B/path", "PASS_B", "TAIL_B"],
  ]) {
    const red = lineage(`from (read_parquet "${uri}") | select { id }`, { detailed: true });
    assert.equal(red.file_sources[0].credentials_redacted, true, uri);
    assert.ok(!red.file_sources[0].path.includes(head), uri);
    assert.ok(!red.file_sources[0].path.includes(tail), uri);
  }
  // Full URI encoded 4, 5, 6, 10 times fails closed without leaking credentials
  let multiEnc = "https://a/?token=SECRET_MULTI";
  for (let rounds = 1; rounds <= 10; rounds++) {
    multiEnc = encodeURIComponent(multiEnc);
    if ([4, 5, 6, 10].includes(rounds)) {
      const detEnc = lineage(`from (read_parquet "https://h/f?next=${multiEnc}")`, { detailed: true });
      assert.equal(detEnc.file_sources[0].credentials_redacted, true, `rounds=${rounds}`);
      assert.equal(detEnc.file_sources[0].path, "https://h/f?next=***", `rounds=${rounds}`);
    }
  }
  // Benign host:port + separate email parameter remains unredacted
  for (const benignUri of [
    "https://h/f?url=https://a.com:443&email=bob@example.com",
    "https://h/f?url=https%3A%2F%2Fa.com%3A443&email=bob%40example.com",
    "https://h/f#route?env=prod",
    "https://h/f#route/subpath",
    "https://h/f?filter=a%3D1",
    "https://h/f?name=a%20b",
    "https://h/f?color=%23ff00aa",
    "https://h/f?url=https://public.example/p",
    "https://h/f?url%3Dhttps://public.example/p",
    "https://h/f?url=https://host/a=b%20c?env=prod",
  ]) {
    const detBenign = lineage(`from (read_parquet "${benignUri}")`, { detailed: true });
    assert.equal(detBenign.file_sources[0].credentials_redacted, false, benignUri);
    assert.equal(detBenign.file_sources[0].path, benignUri, benignUri);
  }
  // 100-table open wildcard chain preserves read_parquet file source without false inlining overflow
  const openChainSrc =
    'let a0 = (from (read_parquet "https://h/file") | derive { k = x + 1 })\n' +
    Array.from({ length: 100 }, (_, i) =>
      `let a${i + 1} = (from a${i} ${"| filter true ".repeat(105)}| select {*})`
    ).join("\n") +
    "\nfrom a100";
  const openDet = lineage(openChainSrc, {
    detailed: true,
    limits: { max_expansion_steps: 100000 },
  });
  assert.equal(openDet.lineage.is_incomplete, false);
  assert.equal(openDet.file_sources.length, 1);
  assert.equal(openDet.file_sources[0].path, "https://h/file");
  // Runtime lineage budget exhaustion clears file_sources & execution_dependencies
  const deepDeriveSrc =
    'from (read_parquet "https://h/file")\n' +
    Array.from({ length: 1100 }, (_, i) => `derive { x${i} = ${i ? `x${i - 1}` : "a"} + 1 }`).join("\n");
  const deepDet = lineage(deepDeriveSrc, { detailed: true, limits: { max_expansion_steps: 50000 } });
  assert.equal(deepDet.lineage.is_incomplete, true);
  assert.equal(deepDet.file_sources.length, 0);
  assert.equal(deepDet.execution_dependencies.length, 0);
  // Keyword `in` and `# comment` inside f-string interpolation format cleanly
  const m4Fmt = format('from t | select { x = f"{a in b:%H}", y = f"{(a + # comment\n b):%H}" }');
  assert.equal(format(m4Fmt), m4Fmt);

  // Cross-let `take 1..` inlining parity across decimal, hex, binary, and octal literals
  const radixPlans = ["1", "0x1", "0b1", "0o1"].map((lit) =>
    inspectPlan(`let q = (from t | sort id | take ${lit}.. | select { id })\nfrom q`, {
      signature_comment: false,
    })
  );
  for (const p of radixPlans) {
    assert.equal(p.ctes.length, 0);
    assert.equal(p.full_sql, radixPlans[0].full_sql);
  }

  // `append` merges window dependencies from BOTH arms (cross-let and direct)
  for (const appSrc of [
    "let q = (\n  from a | group g (sort id | derive { v = lag 1 (x + $left) }) | select { id, v }\n  append (from b | group g (sort id | derive { v = lag 1 (y + $right) }) | select { id, v })\n)\nfrom q | sort id | derive { r = rank v } | select { id, r }",
    "from a | group g (sort id | derive { v = lag 1 (x + $left) }) | select { id, v }\nappend (from b | group g (sort id | derive { v = lag 1 (y + $right) }) | select { id, v })\nsort id | derive { r = rank v } | select { id, r }",
  ]) {
    const appPlan = inspectPlan(appSrc);
    assert.ok(appPlan.full_sql.includes("UNION ALL"));
    assert.ok(appPlan.full_sql.includes("LAG("));
    const appLin = lineage(appSrc, { detailed: true });
    assert.equal(appLin.execution_dependencies.length, 1);
    assert.equal(appLin.execution_dependencies[0].dependency_cids.length, 2);
    assert.deepEqual(appLin.execution_dependencies[0].params, ["left", "right"]);
    const qnames = appLin.execution_dependencies[0].sources.map((s) => s.qualified_name);
    assert.ok(qnames.includes("a.x") && qnames.includes("b.y"));
  }

  // Validation-only inner rank operand does NOT leak params or opacity
  const rrParam = lineage("from t | sort id | derive { r = rank (rank $unused) } | select { r }", {
    detailed: true,
  });
  assert.equal(rrParam.execution_dependencies.length, 1);
  assert.deepEqual(rrParam.execution_dependencies[0].params, []);
  assert.equal(rrParam.execution_dependencies[0].has_opaque_sstring, false);
  const rrSstr = lineage('from t | sort id | derive { r = rank (rank (s"tick()")) } | select { r }', {
    detailed: true,
  });
  assert.equal(rrSstr.execution_dependencies.length, 1);
  assert.equal(rrSstr.execution_dependencies[0].has_opaque_sstring, false);

  // Cross-let consistency with inspectPlan in both directions
  const a1Src = "let q = (from t | sort id | derive { r = rank (lag 1 x) } | select { r, id })\nfrom q | select { id }";
  assert.equal(inspectPlan(a1Src).ctes.length, 0);
  assert.equal(lineage(a1Src, { detailed: true }).execution_dependencies.length, 0);

  const b1Src = "let q = (from t | sort id | derive { v = lag 1 x } | select { id, v })\nfrom q | sort id | derive { r = rank v } | select { id, r }";
  const b1Plan = inspectPlan(b1Src);
  assert.equal(b1Plan.ctes.length, 1);
  assert.ok(b1Plan.full_sql.includes("LAG("));
  assert.equal(lineage(b1Src, { detailed: true }).execution_dependencies.length, 1);

  const b2Src = "let q = (from t | derive { v = lag 1 x } | select { id, v })\nfrom q | sort id | derive { r = rank v } | select { id, r }";
  const b2Plan = inspectPlan(b2Src);
  assert.equal(b2Plan.ctes.length, 1);
  assert.ok(b2Plan.full_sql.includes("LAG("));
  assert.equal(lineage(b2Src, { detailed: true }).execution_dependencies.length, 1);
});

test("all 8 CompileLimits and invalid option errors raise MoonprqlError", () => {
  assert.throws(
    () => format("from employees | select { id }", { limits: { max_source_bytes: 5 } }),
    (err) => err instanceof MoonprqlError && err.code === "source_too_large"
  );
  assert.throws(
    () => parse("from employees | select { id, name }", { limits: { max_tokens: 3 } }),
    (err) => err instanceof MoonprqlError && err.code === "too_many_tokens"
  );
  assert.throws(
    () => parse("from employees | select { id, name }", { limits: { max_ast_nodes: 2 } }),
    (err) => err instanceof MoonprqlError && err.code === "too_many_ast_nodes"
  );
  assert.throws(
    () => parse("from t | select { x = (((1 + 2))) }", { limits: { max_parse_depth: 2 } }),
    (err) => err instanceof MoonprqlError && err.code === "parse_depth_exceeded"
  );
  assert.throws(
    () =>
      resolve("let f = x -> x + 1\nlet g = x -> f (f x)\nfrom t | select { y = g id }", {
        limits: { max_call_depth: 1 },
      }),
    (err) => err instanceof MoonprqlError && err.code === "call_depth_exceeded"
  );
  assert.throws(
    () => resolve("from t | select { a = 1 + 2, b = 3 + 4 }", { limits: { max_expansion_steps: 1 } }),
    (err) => err instanceof MoonprqlError && err.code === "expansion_steps_exceeded"
  );
  assert.throws(
    () =>
      compile("from t | take 10 | filter a > 1 | take 5 | filter b > 2 | select { a }", {
        target: "sql.sqlite",
        limits: { max_cte_count: 1 },
      }),
    (err) => err instanceof MoonprqlError && err.code === "cte_limit_exceeded"
  );
  assert.throws(
    () => compile("from employees | select { id, name }", { limits: { max_output_bytes: 8 } }),
    (err) => err instanceof MoonprqlError && err.code === "output_too_large"
  );
  assert.throws(
    () => compile("from t", { limits: { max_tokens: NaN } }),
    (err) => err instanceof MoonprqlError && err.stage === "options" && err.code === "invalid_limit"
  );
  assert.throws(
    () => compile("from t", { bogusOption: true }),
    (err) => err instanceof MoonprqlError && err.stage === "options" && err.code === "invalid_options"
  );
  assert.throws(
    () => parse("from t", { target: "sql.sqlite" }),
    (err) => err instanceof MoonprqlError && err.stage === "options" && err.code === "invalid_options"
  );
  assert.throws(
    () => resolve("from t", { sql_policy: { sqlite_profile: "minimal" } }),
    (err) => err instanceof MoonprqlError && err.stage === "options" && err.code === "invalid_options"
  );
  assert.throws(
    () => lineage("from t", { bogus: 1 }),
    (err) => err instanceof MoonprqlError && err.stage === "options" && err.code === "invalid_options"
  );
  assert.throws(
    () => compile("from t", { semantic_policy: {}, semanticPolicy: {} }),
    (err) => err instanceof MoonprqlError && err.stage === "options" && err.code === "invalid_options"
  );
  // Hostile / non-JSON-safe JS option shapes must fail with MoonprqlError before serialization
  assert.throws(
    () => compile("from t", { compact: () => false }),
    (err) => err instanceof MoonprqlError && err.stage === "options" && err.code === "invalid_options"
  );
  assert.throws(
    () => compile("from t", JSON.parse('{"limits":{"__proto__":2}}')),
    (err) => err instanceof MoonprqlError && err.stage === "options" && err.code === "invalid_options"
  );
  assert.throws(
    () => compile("from t", JSON.parse('{"__proto__":1}')),
    (err) => err instanceof MoonprqlError && err.stage === "options" && err.code === "invalid_options"
  );
  assert.throws(
    () => compile("from t", { limits: { max_tokens: 1n } }),
    (err) => err instanceof MoonprqlError && err.stage === "options" && err.code === "invalid_limit"
  );
  assert.throws(
    () => compile("from t", { limits: { max_tokens: 1.5 } }),
    (err) => err instanceof MoonprqlError && err.stage === "options" && err.code === "invalid_limit"
  );
  assert.throws(
    () => compile("from t", { limits: { max_tokens: 2147483648 } }),
    (err) => err instanceof MoonprqlError && err.stage === "options" && err.code === "invalid_limit"
  );
  assert.throws(
    () => compile("from t", { limits: { toJSON() { return {}; } } }),
    (err) => err instanceof MoonprqlError && err.stage === "options" && err.code === "invalid_options"
  );
  assert.throws(
    () => compile("from t", { toJSON() { return {}; } }),
    (err) => err instanceof MoonprqlError && err.stage === "options" && err.code === "invalid_options"
  );
  assert.throws(
    () => compile("from t", { [Symbol("k")]: 1 }),
    (err) => err instanceof MoonprqlError && err.stage === "options" && err.code === "invalid_options"
  );
  assert.throws(
    () => compile("from t", { semantic_policy: { strict_duplicate_aliases: () => true } }),
    (err) => err instanceof MoonprqlError && err.stage === "options" && err.code === "invalid_options"
  );
  assert.throws(
    () => compile("from t", { sql_policy: { sqlite_profile: 42 } }),
    (err) => err instanceof MoonprqlError && err.stage === "options" && err.code === "invalid_options"
  );
  assert.throws(
    () => compile("from t", []),
    (err) => err instanceof MoonprqlError && err.stage === "options" && err.code === "invalid_options"
  );
  // Unknown keys with `undefined` value must still be rejected; known keys with `undefined` allowed
  assert.throws(
    () => compile("from t", { limits: { misspelt: undefined } }),
    (err) => err instanceof MoonprqlError && err.stage === "options" && err.code === "invalid_options"
  );
  assert.throws(
    () => compile("from t", { misspelt: undefined }),
    (err) => err instanceof MoonprqlError && err.stage === "options" && err.code === "invalid_options"
  );
  assert.throws(
    () => compile("from t", { semantic_policy: { misspelt: undefined } }),
    (err) => err instanceof MoonprqlError && err.stage === "options" && err.code === "invalid_options"
  );
  assert.throws(
    () => compile("from t", { sql_policy: { misspelt: undefined } }),
    (err) => err instanceof MoonprqlError && err.stage === "options" && err.code === "invalid_options"
  );
  assert.ok(compile("from t", { limits: { max_tokens: undefined }, compact: undefined }).includes("SELECT"));
  // Accessor / throwing getter properties must raise MoonprqlError (never raw TypeError)
  assert.throws(
    () =>
      compile("from t", {
        get compact() {
          throw new TypeError("boom");
        },
      }),
    (err) => err instanceof MoonprqlError && err.stage === "options" && err.code === "invalid_options"
  );
  assert.throws(
    () =>
      compile("from t", {
        limits: {
          get max_tokens() {
            return 100;
          },
        },
      }),
    (err) => err instanceof MoonprqlError && err.stage === "options" && err.code === "invalid_options"
  );
  // Revoked Proxy in root or nested options must raise MoonprqlError (never raw TypeError)
  const revRoot = Proxy.revocable({}, {});
  revRoot.revoke();
  assert.throws(
    () => compile("from t", revRoot.proxy),
    (err) => err instanceof MoonprqlError && err.stage === "options" && err.code === "invalid_options"
  );
  const revNested = Proxy.revocable({}, {});
  revNested.revoke();
  assert.throws(
    () => compile("from t", { limits: revNested.proxy }),
    (err) => err instanceof MoonprqlError && err.stage === "options" && err.code === "invalid_options"
  );
});
