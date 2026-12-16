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
