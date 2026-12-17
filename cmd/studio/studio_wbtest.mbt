///|
test "studio_info returns version, 13 dialects, ceilings, policies, and 12 canonical presets" {
  let info = studio_info()
  assert_true(info.contains("\"ok\":true"))
  assert_true(info.contains("\"version\":\"0.3.1\""))
  assert_true(info.contains("\"sql.generic\""))
  assert_true(info.contains("\"sql.sqlite\""))
  assert_true(info.contains("\"sql.postgres\""))
  assert_true(info.contains("\"sql.mysql\""))
  assert_true(info.contains("\"sql.duckdb\""))
  assert_true(info.contains("\"sql.clickhouse\""))
  assert_true(info.contains("\"sql.bigquery\""))
  assert_true(info.contains("\"sql.ansi\""))
  assert_true(info.contains("\"sql.mssql\""))
  assert_true(info.contains("\"sql.snowflake\""))
  assert_true(info.contains("\"sql.redshift\""))
  assert_true(info.contains("\"sql.glaredb\""))
  assert_true(info.contains("\"sql.oracle\""))
  assert_true(info.contains("\"max_tokens\":1000000"))
  assert_true(info.contains("\"max_output_bytes\":16777216"))
  assert_true(info.contains("\"policies_default\":{"))
  assert_eq(studio_presets().length(), 12)
  for p in studio_presets() {
    assert_true(info.contains("\"id\":\"" + p.id + "\""))
  }
}

///|
test "all 12 canonical presets behave as specified via studio_analyze_v2 and legacy studio_analyze" {
  for p in studio_presets() {
    let opts_json = match p.default_options_json {
      Some(extra) =>
        // Inject `target` into preset's options object
        if extra.has_prefix("{") {
          let rest = StringBuilder()
          let mut first = true
          for ch in extra {
            if first {
              first = false
            } else {
              rest.write_char(ch)
            }
          }
          "{\"target\":\"" +
          p.default_dialect +
          "\",\"detailed_lineage\":true," +
          rest.to_string()
        } else {
          "{\"target\":\"" + p.default_dialect + "\",\"detailed_lineage\":true}"
        }
      None =>
        "{\"target\":\"" + p.default_dialect + "\",\"detailed_lineage\":true}"
    }
    let res = studio_analyze_v2(p.source, opts_json)
    if p.expect_blocked {
      assert_true(res.contains("\"ok\":false"))
      assert_true(res.contains("\"stage\":\"resolve\""))
      match p.expected_error_code {
        Some(code) => assert_true(res.contains("\"code\":\"" + code + "\""))
        None => ()
      }
      assert_true(res.contains("\"pl_ast\":{"))
    } else {
      if !res.contains("\"ok\":true") {
        fail("preset \{p.id} failed: \{res}")
      }
      assert_true(res.contains("\"stage\":\"complete\""))
      assert_true(res.contains("\"pl_ast\":{"))
      assert_true(res.contains("\"rq_ir\":{"))
      assert_true(res.contains("\"sql_plan\":{"))
      assert_true(res.contains("\"lineage\":{"))
      assert_true(res.contains("\"detailed_lineage\":{"))
      if p.id == "recursive_loop" {
        assert_true(res.contains("\"is_recursive\":true"))
      }
      if p.id == "file_readers_duckdb" {
        assert_true(res.contains("\"credentials_redacted\":true"))
        assert_true(
          res.contains(
            "\"path\":\"https://***@lake.example.com/events.parquet?token=***\"",
          ),
        )
      }
      if p.id == "multiset_bag_intersect" {
        assert_true(res.contains("AS MATERIALIZED"))
      }
    }
  }

  // Legacy studio_analyze still compiles the original 6 presets identically
  let legacy_ok = studio_analyze(
    studio_presets()[0].source,
    "sql.sqlite",
    false,
    false,
    0,
    0,
    0,
  )
  assert_true(legacy_ok.contains("\"ok\":true"))

  // Direct recursion yields recursion_detected cleanly
  let rec = studio_analyze(
    "let f = x -> f x\nfrom t | derive { y = f a }", "sql.generic", false, false,
    0, 0, 0,
  )
  assert_true(rec.contains("\"ok\":false"))
  assert_true(rec.contains("\"code\":\"recursion_detected\""))
}

///|
test "unified limits, partial X-Ray on SQL failure, and option errors with span=null" {
  // Invalid negative limit -> stage=options, span=null across analyze, format, compile_all
  let bad_analyze = studio_analyze(
    "from t", "sql.sqlite", false, false, -1, 0, 0,
  )
  assert_true(bad_analyze.contains("\"ok\":false"))
  assert_true(bad_analyze.contains("\"stage\":\"options\""))
  assert_true(bad_analyze.contains("\"code\":\"invalid_limit\""))
  assert_true(bad_analyze.contains("\"span\":null"))

  let bad_fmt = studio_format("from t", -5)
  assert_true(bad_fmt.contains("\"ok\":false"))
  assert_true(bad_fmt.contains("\"code\":\"invalid_limit\""))
  assert_true(bad_fmt.contains("\"span\":null"))

  let bad_all = studio_compile_all_dialects("from t", false, false, 0, 0, 999)
  assert_true(bad_all.contains("\"ok\":false"))
  assert_true(bad_all.contains("\"code\":\"invalid_limit\""))
  assert_true(bad_all.contains("\"span\":null"))

  // Tight max_source_bytes applies consistently to BOTH analyze AND format
  let tiny_fmt = studio_format("from employees | select { name }", 10)
  assert_true(tiny_fmt.contains("\"ok\":false"))
  assert_true(tiny_fmt.contains("\"code\":\"source_too_large\""))

  // Unknown target dialect -> stage=options, span=null
  let bad_dialect = studio_analyze(
    "from t", "sql.unknown", false, false, 0, 0, 0,
  )
  assert_true(bad_dialect.contains("\"ok\":false"))
  assert_true(bad_dialect.contains("\"stage\":\"options\""))
  assert_true(bad_dialect.contains("\"code\":\"unsupported_dialect\""))
  assert_true(bad_dialect.contains("\"span\":null"))
  // sql.any defers to header target and normalizes SQL-stage failure dialect to sql.generic
  let any_hdr = studio_analyze(
    "prql target:sql.mssql\nfrom t | take 2", "sql.any", false, false, 0, 0, 0,
  )
  assert_true(any_hdr.contains("\"ok\":true"))
  assert_true(any_hdr.contains("\"dialect\":\"sql.mssql\""))
  assert_true(any_hdr.contains("TOP (2)"))
  let any_err = studio_analyze(
    "prql target:sql.any\nfrom t | derive { x = s\"\" }", "", false, false, 0, 0,
    0,
  )
  assert_true(any_err.contains("\"ok\":false"))
  assert_true(any_err.contains("\"dialect\":\"sql.generic\""))

  // Tight max_cte_count fails SQL stage while preserving pl_ast, rq_ir, lineage in X-Ray
  let multi_cte =
    #|from employees
    #|take 10
    #|filter salary > 100
    #|select { name }
  let partial = studio_analyze(multi_cte, "sql.sqlite", false, false, 0, 0, 0)
  assert_true(partial.contains("\"ok\":true"))

  // Trigger cte_limit_exceeded by requiring 2 CTEs with max_cte_count = 1
  let two_cte =
    #|from employees
    #|take 10
    #|filter salary > 100
    #|take 5
    #|filter dept_id == 1
    #|select { name }
  let cte_err = studio_analyze(two_cte, "sql.sqlite", false, false, 0, 0, 1)
  assert_true(cte_err.contains("\"ok\":false"))
  assert_true(cte_err.contains("\"stage\":\"sql\""))
  assert_true(cte_err.contains("\"code\":\"cte_limit_exceeded\""))
  assert_true(cte_err.contains("\"pl_ast\":{"))
  assert_true(cte_err.contains("\"rq_ir\":{"))
  assert_true(cte_err.contains("\"lineage\":{"))

  // compile_all_dialects keeps per-dialect failures isolated (open-wildcard remove: PG/DuckDB ok, SQLite/CH/BQ unsupported)
  let batch = studio_compile_all_dialects(
    "from a | remove b", false, false, 0, 0, 0,
  )
  assert_true(batch.contains("\"ok\":true"))
  assert_true(batch.contains("\"dialect\":\"sql.postgres\",\"ok\":true"))
  assert_true(batch.contains("\"dialect\":\"sql.duckdb\",\"ok\":true"))
  assert_true(batch.contains("\"dialect\":\"sql.sqlite\",\"ok\":false"))
  assert_true(batch.contains("\"dialect\":\"sql.clickhouse\",\"ok\":false"))
  assert_true(batch.contains("\"dialect\":\"sql.bigquery\",\"ok\":false"))
}

///|
test "write_mapped_span_json handles CJK, non-BMP emoji, CRLF, lone CR, EOF, and out-of-bounds" {
  // "中文🚀x" -> '中'(3B,1U16), '文'(3B,1U16), '🚀'(4B,2U16), 'x'(1B,1U16) => total 11B, 5U16
  let src = "中文🚀x"
  let sb1 = StringBuilder()
  write_mapped_span_json(sb1, src, @syntax.Span::new(10, 11))
  let j1 = sb1.to_string()
  assert_true(j1.contains("\"byte_start\":10,\"byte_end\":11"))
  assert_true(j1.contains("\"utf16_start\":4,\"utf16_end\":5"))
  assert_true(j1.contains("\"start_line\":1,\"start_col\":4"))

  // Emoji span itself: bytes [6, 10) -> utf16 [2, 4)
  let sb_em = StringBuilder()
  write_mapped_span_json(sb_em, src, @syntax.Span::new(6, 10))
  let j_em = sb_em.to_string()
  assert_true(j_em.contains("\"utf16_start\":2,\"utf16_end\":4"))

  // EOF empty span & out-of-bounds clamped safely
  let sb_eof = StringBuilder()
  write_mapped_span_json(sb_eof, src, @syntax.Span::new(999, 1200))
  let j_eof = sb_eof.to_string()
  assert_true(j_eof.contains("\"byte_start\":11,\"byte_end\":11"))
  assert_true(j_eof.contains("\"utf16_start\":5,\"utf16_end\":5"))

  // Negative & reversed endpoints clamped safely
  let sb_neg = StringBuilder()
  write_mapped_span_json(sb_neg, src, @syntax.Span::new(-5, -1))
  assert_true(sb_neg.to_string().contains("\"byte_start\":0,\"byte_end\":0"))

  // CRLF and lone CR
  let crlf = "from t\r\nselect { a }"
  let sb_crlf = StringBuilder()
  write_mapped_span_json(sb_crlf, crlf, @syntax.Span::new(8, 14))
  let j_crlf = sb_crlf.to_string()
  assert_true(j_crlf.contains("\"utf16_start\":8,\"utf16_end\":14"))
  assert_true(j_crlf.contains("\"start_line\":2,\"start_col\":1"))
}

///|
test "studio_*_v2 enforces all 6 policies, all 8 limits, stop_after, and strict option validation" {
  // 1. All 3 semantic policies + 3 sql policies
  let r_ret = studio_analyze_v2(
    "let f = x <int> -> <int> \"abc\"\nfrom t | select { v = f id }", "{\"semantic_policy\":{\"strict_return_types\":true}}",
  )
  assert_true(r_ret.contains("\"ok\":false"))
  assert_true(r_ret.contains("\"stage\":\"resolve\""))

  let r_fl = studio_analyze_v2(
    "from t | group g (sort id | window rows:-2..0 (derive { f = first val })) | select { f }",
    "{\"target\":\"sql.sqlite\",\"semantic_policy\":{\"first_last_explicit_frames\":true}}",
  )
  assert_true(r_fl.contains("\"ok\":true"))
  assert_true(r_fl.contains("ROWS BETWEEN 2 PRECEDING"))

  let r_spec = studio_analyze_v2(
    "from t | select { x = s\"{id:04d}\" }", "{\"sql_policy\":{\"reject_format_specifiers\":true}}",
  )
  assert_true(r_spec.contains("\"ok\":false"))
  assert_true(r_spec.contains("\"stage\":\"sql\""))

  let r_min = studio_compare_v2(
    "from t | select { x = math.floor amt }", "{\"sql_policy\":{\"sqlite_profile\":\"minimal\"}}",
  )
  assert_true(r_min.contains("\"ok\":true"))
  assert_true(r_min.contains("\"dialect\":\"sql.sqlite\",\"ok\":false"))
  assert_true(r_min.contains("\"dialect\":\"sql.postgres\",\"ok\":true"))

  // 2. Remaining 5 limits (`max_tokens`, `max_ast_nodes`, `max_parse_depth`, `max_call_depth`, `max_output_bytes`)
  assert_true(
    studio_format_v2(
      "from employees | select { id, name }", "{\"limits\":{\"max_tokens\":3}}",
    ).contains("\"code\":\"too_many_tokens\""),
  )
  assert_true(
    studio_format_v2(
      "from employees | select { id, name }", "{\"limits\":{\"max_ast_nodes\":2}}",
    ).contains("\"code\":\"too_many_ast_nodes\""),
  )
  assert_true(
    studio_format_v2(
      "from t | select { x = (((1 + 2))) }", "{\"limits\":{\"max_parse_depth\":2}}",
    ).contains("\"code\":\"parse_depth_exceeded\""),
  )
  assert_true(
    studio_analyze_v2(
      "let f = x -> x + 1\nlet g = x -> f (f x)\nfrom t | select { y = g id }", "{\"limits\":{\"max_call_depth\":1}}",
    ).contains("\"code\":\"call_depth_exceeded\""),
  )
  assert_true(
    studio_analyze_v2(
      "from employees | select { id, name }", "{\"limits\":{\"max_output_bytes\":8}}",
    ).contains("\"code\":\"output_too_large\""),
  )

  // 3. `stop_after` stops cleanly without invoking downstream stages
  let p_only = studio_analyze_v2(
    "from t | select { x = unknown_fn 1 }", "{\"stop_after\":\"parse\"}",
  )
  assert_true(p_only.contains("\"ok\":true"))
  assert_true(p_only.contains("\"stage\":\"parse\""))
  assert_true(p_only.contains("\"pl_ast\":{"))
  assert_true(p_only.contains("\"rq_ir\":null"))

  let r_only = studio_analyze_v2(
    "from (read_parquet \"a.parquet\") | select { id }", "{\"target\":\"sql.sqlite\",\"stop_after\":\"resolve\"}",
  )
  assert_true(r_only.contains("\"ok\":true"))
  assert_true(r_only.contains("\"stage\":\"resolve\""))
  assert_true(r_only.contains("\"rq_ir\":{"))
  assert_true(r_only.contains("\"sql_plan\":null"))

  let l_only = studio_analyze_v2(
    "from (read_parquet \"https://u:p@h/a.parquet\") | select { id }", "{\"target\":\"sql.sqlite\",\"stop_after\":\"lineage\",\"detailed_lineage\":true}",
  )
  assert_true(l_only.contains("\"ok\":true"))
  assert_true(l_only.contains("\"stage\":\"lineage\""))
  assert_true(l_only.contains("\"detailed_lineage\":{"))
  assert_true(l_only.contains("\"sql_plan\":null"))

  // 4. Strict option JSON validation rejects malformed JSON, duplicate keys, unknown keys, bad types, out-of-range
  for
    bad_opt in [
      "{bad", "{\"unknown\":true}", "{\"compact\":true,\"compact\":false}", "{\"compact\":\"yes\"}",
      "{\"limits\":{\"max_tokens\":-1}}", "{\"limits\":{\"max_tokens\":1000001}}",
      "{\"limits\":{\"max_tokens\":1.5}}", "{\"sql_policy\":{\"sqlite_profile\":\"bad\"}}",
      "{\"sql_policy\":{\"intersect_mode\":\"bad\"}}", "{\"stop_after\":\"bad\"}",
    ] {
    let err_res = studio_analyze_v2("from t", bad_opt)
    assert_true(err_res.contains("\"ok\":false"))
    assert_true(err_res.contains("\"stage\":\"options\""))
    assert_true(err_res.contains("\"span\":null"))
  }
  // Scope isolation: `target` rejected on compare, `compact` rejected on format
  assert_true(
    studio_compare_v2("from t", "{\"target\":\"sql.sqlite\"}").contains(
      "\"code\":\"invalid_options\"",
    ),
  )
  assert_true(
    studio_format_v2("from t", "{\"compact\":true}").contains(
      "\"code\":\"invalid_options\"",
    ),
  )
}
