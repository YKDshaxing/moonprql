///|
priv struct StudioPreset {
  id : String
  title : String
  category : String
  description : String
  default_dialect : String
  expect_blocked : Bool
  expected_error_code : String?
  default_options_json : String?
  source : String
}

///|
fn studio_presets() -> Array[StudioPreset] {
  [
    {
      id: "ecommerce_funnel",
      title: "E-Commerce Funnel (Multi-CTE Anchor)",
      category: "analytics",
      description: "Multi-stage filter, derive, group/aggregate, and post-aggregate filter demonstrating automatic CTE anchor splitting and column lineage.",
      default_dialect: "sql.sqlite",
      expect_blocked: false,
      expected_error_code: None,
      default_options_json: None,
      source: (
        #|from orders
        #|filter status != "cancelled"
        #|derive {
        #|  gross_amount = quantity * unit_price,
        #|  net_amount = quantity * unit_price - discount,
        #|}
        #|filter net_amount > 50
        #|group { channel } (
        #|  aggregate {
        #|    order_count = count this,
        #|    total_gross = sum gross_amount,
        #|    total_net = sum net_amount,
        #|    avg_net = average net_amount,
        #|  }
        #|)
        #|derive { margin_ratio = total_net / total_gross }
        #|filter total_net > 100
        #|sort { -total_net, channel }
      ),
    },
    {
      id: "retention_window",
      title: "Retention Window (QUALIFY vs CTE)",
      category: "window",
      description: "Partitioned rolling sum frame (rows:-2..0) with lag/rank and post-window filter: emits QUALIFY on DuckDB/BigQuery and an Anchor CTE on SQLite/Postgres.",
      default_dialect: "sql.duckdb",
      expect_blocked: false,
      expected_error_code: None,
      default_options_json: None,
      source: (
        #|from daily_metrics
        #|group { user_id } (
        #|  sort { day_num }
        #|  window rows:-2..0 (
        #|    derive {
        #|      rolling_3d_spend = sum spend,
        #|      prev_spend = lag 1 spend,
        #|      day_rank = rank this,
        #|    }
        #|  )
        #|)
        #|filter rolling_3d_spend >= 100
        #|sort { user_id, day_num }
        #|select { user_id, day_num, spend, rolling_3d_spend, prev_spend, day_rank }
      ),
    },
    {
      id: "multi_table_join",
      title: "Multi-Table & Self-Join Lineage",
      category: "lineage",
      description: "Joins employees with departments and self-joins employees as managers (emp vs mgr), illustrating alias-disambiguated edge lineage and f-string multi-source columns.",
      default_dialect: "sql.postgres",
      expect_blocked: false,
      expected_error_code: None,
      default_options_json: None,
      source: (
        #|from emp = employees
        #|join side:left dept = departments (emp.dept_id == dept.id)
        #|join side:left mgr = employees (emp.manager_id == mgr.id)
        #|filter emp.salary >= 50000
        #|derive {
        #|  total_comp = emp.salary + (emp.bonus ?? 0),
        #|  dept_label = f"{dept.name} ({emp.name})",
        #|}
        #|sort { -total_comp, emp.id }
        #|select {
        #|  emp_id = emp.id,
        #|  emp_name = emp.name,
        #|  mgr_name = mgr.name,
        #|  dept_name = dept.name,
        #|  total_comp,
        #|  dept_label,
        #|}
      ),
    },
    {
      id: "recursive_loop",
      title: "Recursive Loop (WITH RECURSIVE)",
      category: "recursive",
      description: "Recursive sequence expansion using PRQL loop, demonstrating WITH RECURSIVE CTE planning, RQ Loop back-edges, and looped lineage tags.",
      default_dialect: "sql.sqlite",
      expect_blocked: false,
      expected_error_code: None,
      default_options_json: None,
      source: (
        #|from [{ n = 1, running_total = 1 }]
        #|loop (
        #|  filter n < 5
        #|  select {
        #|    n = n + 1,
        #|    running_total = running_total + n + 1,
        #|  }
        #|)
        #|sort { n }
      ),
    },
    {
      id: "identifier_escaping",
      title: "Identifier Injection Escaping",
      category: "security",
      description: "Adversarial table and column identifiers containing double/single quotes, semicolons, SQL comments, and reserved keywords safely quoted across all 13 SQL dialects.",
      default_dialect: "sql.sqlite",
      expect_blocked: false,
      expected_error_code: None,
      default_options_json: None,
      source: (
        #|from `audit; DROP TABLE users;--`
        #|derive {
        #|  `select` = `"quoted" col` + 1,
        #|  `o'clock "group"` = `user's name`,
        #|}
        #|sort { `select` }
        #|select {
        #|  `select`,
        #|  `o'clock "group"`,
        #|}
      ),
    },
    {
      id: "macro_bomb_defense",
      title: "Exponential Macro Bomb Defense",
      category: "security",
      description: "Nested exponential macro expansion (2^13 calls) deterministically intercepted by CompileLimits::max_expansion_steps without hanging the Web Worker.",
      default_dialect: "sql.generic",
      expect_blocked: true,
      expected_error_code: Some("expansion_steps_exceeded"),
      default_options_json: None,
      source: (
        #|let dup = x -> x + x
        #|from metrics
        #|derive {
        #|  exploded = dup (dup (dup (dup (dup (dup (dup (dup (dup (dup (dup (dup (dup amount))))))))))))
        #|}
      ),
    },
    {
      id: "types_and_modules",
      title: "Modules, Type Aliases & Imports",
      category: "language",
      description: "PRQL module definitions, structural type aliases, selective imports, and partial function application compiled cleanly to SQL.",
      default_dialect: "sql.sqlite",
      expect_blocked: false,
      expected_error_code: None,
      default_options_json: None,
      source: (
        #|module pricing {
        #|  type Amount = int
        #|  let apply_fee = rate x <Amount> -> x + rate
        #|}
        #|import pricing.Amount
        #|import add_fee = pricing.apply_fee
        #|import std.math.abs
        #|let with_flat_fee = add_fee 5
        #|from [{ id = 1, raw = -40 }, { id = 2, raw = 25 }]
        #|derive { final_amt = with_flat_fee (abs raw) }
        #|sort { id }
        #|select { id, final_amt }
      ),
    },
    {
      id: "from_text_csv_json",
      title: "Inline CSV & JSON (from_text)",
      category: "language",
      description: "Parses inline CSV and JSON tables via from_text, joins them, and aggregates totals without external table dependencies.",
      default_dialect: "sql.sqlite",
      expect_blocked: false,
      expected_error_code: None,
      default_options_json: None,
      source: (
        #|let rates = (
        #|  from_text format:json """{"columns":["tier","mult"],"data":[["gold",2],["silver",1]]}"""
        #|)
        #|from_text """
        #|tier,units
        #|gold,10
        #|silver,7
        #|gold,5
        #|"""
        #|join r = rates (==tier)
        #|group { tier = r.tier } (
        #|  aggregate { weighted = sum ((units | as int) * r.mult) }
        #|)
        #|sort { -weighted, tier }
      ),
    },
    {
      id: "file_readers_duckdb",
      title: "DuckDB File Readers & Detailed Lineage",
      category: "lineage",
      description: "Reads external Parquet files with hive_partitioning and demonstrates URI credential redaction in detailed lineage.",
      default_dialect: "sql.duckdb",
      expect_blocked: false,
      expected_error_code: None,
      default_options_json: None,
      source: (
        #|from (
        #|  read_parquet "https://analyst:secret@lake.example.com/events.parquet?token=tok_demo" hive_partitioning:true
        #|)
        #|filter status == "ok"
        #|group { region } (
        #|  aggregate {
        #|    event_count = count this,
        #|    total_revenue = sum revenue,
        #|  }
        #|)
        #|sort { -total_revenue, region }
      ),
    },
    {
      id: "math_and_text_std",
      title: "Standard Math & Text Library",
      category: "analytics",
      description: "Uses std.math and std.text helpers (round, floor, sqrt, lower, trim, replace, starts_with) across dialects and SQLite profiles.",
      default_dialect: "sql.postgres",
      expect_blocked: false,
      expected_error_code: None,
      default_options_json: None,
      source: (
        #|from [{ id = 1, tag = "  Alpha_01  ", score = 15.75 }]
        #|derive {
        #|  clean_tag = text.lower (text.trim tag),
        #|  prefix_ok = text.starts_with "alpha" (text.lower (text.trim tag)),
        #|  floored = math.floor score,
        #|  rounded = math.round 1 score,
        #|  root_val = math.sqrt 16.0,
        #|}
        #|select { id, clean_tag, prefix_ok, floored, rounded, root_val }
      ),
    },
    {
      id: "strict_policy_guard",
      title: "Strict Duplicate Alias Policy Guard",
      category: "security",
      description: "Demonstrates SemanticPolicy::strict_duplicate_aliases rejecting silent duplicate output column aliases before SQL generation.",
      default_dialect: "sql.sqlite",
      expect_blocked: true,
      expected_error_code: Some("duplicate_column"),
      default_options_json: Some(
        "{\"semantic_policy\":{\"strict_duplicate_aliases\":true}}",
      ),
      source: (
        #|from employees
        #|select {
        #|  score = salary,
        #|  score = bonus,
        #|}
      ),
    },
    {
      id: "multiset_bag_intersect",
      title: "Multiset Bag Intersect (SQLite BagAll)",
      category: "analytics",
      description: "Opt-in SqlPolicy::intersect_mode = bag-all preserves exact duplicate row multiplicity in SQLite via MATERIALIZED CTEs and ROW_NUMBER pairing.",
      default_dialect: "sql.sqlite",
      expect_blocked: false,
      expected_error_code: None,
      default_options_json: Some(
        "{\"sql_policy\":{\"intersect_mode\":\"bag-all\"}}",
      ),
      source: (
        #|from [{ id = 1 }, { id = 1 }, { id = 2 }, { id = 3 }]
        #|intersect (
        #|  from [{ id = 1 }, { id = 1 }, { id = 1 }, { id = 2 }]
        #|)
        #|sort { id }
      ),
    },
  ]
}
