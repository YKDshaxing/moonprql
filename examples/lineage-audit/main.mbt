///|
fn main {
  let prql =
    #|prql target:sql.duckdb
    #|
    #|let paid_orders = (
    #|  from orders
    #|  filter status == "paid" && quantity >= $min_qty
    #|  derive { net_rev = quantity * unit_price - (discount ?? 0.0) }
    #|)
    #|
    #|from o=paid_orders
    #|join side:inner e=employees (o.emp_id == e.id)
    #|join side:left d=departments (e.dept_id == d.id)
    #|group { d.region, e.dept } (
    #|  aggregate {
    #|    order_count = count this,
    #|    total_rev = sum o.net_rev,
    #|  }
    #|)
    #|sort { -total_rev, region, dept }
    #|window expanding:true (
    #|  derive { running_rev = sum total_rev }
    #|)
    #|select { region, dept, order_count, total_rev, running_rev }
    #|
  println("=== MoonPRQL v\{@moonprql.version()} — Column Lineage Audit ===")
  match @moonprql.lineage(prql) {
    Ok(lin) => {
      println("Source tables (\{lin.source_tables.length()}):")
      for tbl in lin.source_tables {
        let joined_path = tbl.path.join(".")
        println("  - [\{tbl.kind.as_str()}] \{joined_path}")
      }
      let params_str = lin.predicate_params.join(", ")
      println("Predicate params: \{params_str}")
      println("Output columns (\{lin.columns.length()}):")
      for col in lin.columns {
        let col_name = match col.name {
          Some(n) => n
          None => "<unnamed>"
        }
        let srcs : Array[String] = []
        for s in col.sources {
          srcs.push("\{s.qualified_name()} (\{s.role.as_str()})")
        }
        let tags : Array[String] = []
        for t in col.transforms {
          tags.push(t.as_str())
        }
        let srcs_str = srcs.join(", ")
        let tags_str = tags.join(", ")
        println(
          "  - \{col_name}: sources=[\{srcs_str}] transforms=[\{tags_str}]",
        )
      }
      println("\n--- Deterministic Lineage JSON ---")
      println(lin.to_json())
    }
    Err(err) => {
      println("lineage error: \{err.render(prql)}")
      abort("lineage failed")
    }
  }
}
