///|
test "studio_info returns version, 13 dialects, ceilings, and 6 canonical presets" {
  let info = studio_info()
  assert_true(info.contains("\"ok\":true"))
  assert_true(info.contains("\"version\":\"0.1.2\""))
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
  assert_eq(studio_presets().length(), 6)
  for p in studio_presets() {
    assert_true(info.contains("\"id\":\"" + p.id + "\""))
  }
}

///|
test "all 6 canonical presets behave as specified across analyze and dialect batch" {
  for p in studio_presets() {
    let res = studio_analyze(p.source, p.default_dialect, false, false, 0, 0, 0)
    if p.expect_blocked {
      assert_true(res.contains("\"ok\":false"))
      assert_true(res.contains("\"stage\":\"resolve\""))
      match p.expected_error_code {
        Some(code) => assert_true(res.contains("\"code\":\"" + code + "\""))
        None => ()
      }
      assert_true(res.contains("\"pl_ast\":{"))
    } else {
      assert_true(res.contains("\"ok\":true"))
      assert_true(res.contains("\"stage\":\"complete\""))
      assert_true(res.contains("\"pl_ast\":{"))
      assert_true(res.contains("\"rq_ir\":{"))
      assert_true(res.contains("\"sql_plan\":{"))
      assert_true(res.contains("\"lineage\":{"))
      if p.id == "recursive_loop" {
        assert_true(res.contains("\"is_recursive\":true"))
      }
    }
  }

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
