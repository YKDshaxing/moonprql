///|
/// Compiled SQL `LIMIT` / `OFFSET` clause derived from a 1-based inclusive `@rq.Take`.
priv enum LimitClause {
  /// `take 1..` (all rows from row 1 onward; omit redundant `LIMIT`/`OFFSET`).
  NoOp
  /// Static `(limit, offset)` pair (`None` = omitted).
  Static(Int64?, Int64?)
  /// Parameterized `take $n` -> `LIMIT $n`.
  ParamLimit(String)
}

///|
/// Compose two row slices over the same ordering. Return None when their
/// offsets cannot be combined into a single SQL LIMIT/OFFSET.
fn combine_take_clauses(
  first : LimitClause,
  second : LimitClause,
) -> LimitClause? {
  guard first is Static(first_limit, first_offset) else { return None }
  if second is NoOp {
    return Some(first)
  }
  guard second is Static(second_limit, second_offset) else { return None }
  let start = first_offset.unwrap_or(0L)
  let skip = second_offset.unwrap_or(0L)
  let limit = match first_limit {
    Some(n) => {
      let remaining = (n - skip).max(0L)
      Some(second_limit.unwrap_or(remaining).min(remaining))
    }
    None => second_limit
  }
  if limit == Some(0L) {
    return Some(Static(limit, None))
  }
  if start > 9223372036854775807L - skip {
    return None
  }
  let offset = start + skip
  Some(Static(limit, if offset == 0L { None } else { Some(offset) }))
}

///|
/// Validate and evaluate a 1-based inclusive `@rq.Take` into a `LimitClause`,
/// guarding against `Int64` overflow (`take 1..INT64_MAX` handled without subtraction).
fn eval_take_clause(
  take : @rq.Take,
  dialect : Dialect,
  span : @syntax.Span,
) -> Result[LimitClause, SqlError] {
  if !take.partition.is_empty() {
    return Err(
      SqlError::new(
        UnsupportedFeature,
        "partitioned `take` (top-N per group) is not supported yet in SQL backend",
        span,
      ),
    )
  }
  match (take.range_start, take.range_end) {
    (None, None) =>
      Err(
        SqlError::new(
          InvalidTakeRange,
          "unbounded `take` range `..` is invalid",
          span,
        ),
      )
    (None, Some(end_expr)) =>
      match end_expr.kind {
        Param(name) =>
          match validate_param_name(name, dialect, end_expr.span) {
            Ok(p) => Ok(ParamLimit(p))
            Err(e) => Err(e)
          }
        _ =>
          match eval_const_int64(end_expr) {
            Some(n) if n >= 0L => Ok(Static(Some(n), None))
            Some(n) =>
              Err(
                SqlError::new(
                  InvalidTakeRange,
                  "`take` count cannot be negative, got \{n}",
                  end_expr.span,
                ),
              )
            None =>
              Err(
                SqlError::new(
                  UnsupportedFeature,
                  "non-static `take` end bound is not supported in SQL codegen",
                  end_expr.span,
                ),
              )
          }
      }
    (Some(start_expr), None) =>
      match start_expr.kind {
        Param(_) =>
          Err(
            SqlError::new(
              UnsupportedFeature,
              "parameterized `take` start offset is not supported in SQL codegen",
              start_expr.span,
            ),
          )
        _ =>
          match eval_const_int64(start_expr) {
            Some(1L) => Ok(NoOp)
            Some(s) if s >= 2L =>
              match dialect {
                Bigquery =>
                  Err(
                    SqlError::new(
                      UnsupportedFeature,
                      "open-ended `take \{s}..` (OFFSET without LIMIT) is not supported in `sql.bigquery`",
                      span,
                      hint="specify an explicit upper bound such as `take \{s}..1000`",
                    ),
                  )
                _ => Ok(Static(None, Some(s - 1L)))
              }
            Some(s) =>
              Err(
                SqlError::new(
                  InvalidTakeRange,
                  "`take` range start must be >= 1 (1-based inclusive), got \{s}",
                  start_expr.span,
                ),
              )
            None =>
              Err(
                SqlError::new(
                  UnsupportedFeature,
                  "non-static `take` start bound is not supported in SQL codegen",
                  start_expr.span,
                ),
              )
          }
      }
    (Some(start_expr), Some(end_expr)) => {
      match (start_expr.kind, end_expr.kind) {
        (Param(_), _) | (_, Param(_)) =>
          return Err(
            SqlError::new(
              UnsupportedFeature,
              "parameterized `take` range bounds `start..end` are not supported in SQL codegen",
              span,
            ),
          )
        _ => ()
      }
      let start_val = match eval_const_int64(start_expr) {
        Some(s) if s >= 1L => s
        Some(s) =>
          return Err(
            SqlError::new(
              InvalidTakeRange,
              "`take` range start must be >= 1 (1-based inclusive), got \{s}",
              start_expr.span,
            ),
          )
        None =>
          return Err(
            SqlError::new(
              UnsupportedFeature,
              "non-static `take` start bound is not supported in SQL codegen",
              start_expr.span,
            ),
          )
      }
      let end_val = match eval_const_int64(end_expr) {
        Some(e) if e >= 0L => e
        Some(e) =>
          return Err(
            SqlError::new(
              InvalidTakeRange,
              "`take` range end cannot be negative, got \{e}",
              end_expr.span,
            ),
          )
        None =>
          return Err(
            SqlError::new(
              UnsupportedFeature,
              "non-static `take` end bound is not supported in SQL codegen",
              end_expr.span,
            ),
          )
      }
      if start_val > end_val {
        return Err(
          SqlError::new(
            InvalidTakeRange,
            "invalid `take` range: start (\{start_val}) must be <= end (\{end_val})",
            span,
          ),
        )
      }
      if start_val == 1L {
        // Avoids `(end - start) + 1` overflow when `end == INT64_MAX` and omits redundant OFFSET 0.
        return Ok(Static(Some(end_val), None))
      }
      let diff = end_val - start_val
      if diff == 9223372036854775807L {
        return Err(
          SqlError::new(
            InvalidTakeRange,
            "`take` range span overflows 64-bit integer limit",
            span,
          ),
        )
      }
      Ok(Static(Some(diff + 1L), Some(start_val - 1L)))
    }
  }
}

///|
/// Compile a `LimitClause` into a structured `SqlPagination` for `dialect`
/// (`TOP (N)` / `OFFSET..FETCH` on MSSQL, ANSI/Oracle `OFFSET..FETCH`, Snowflake `LIMIT NULL OFFSET M`, etc.).
fn plan_pagination(clause : LimitClause, dialect : Dialect) -> SqlPagination {
  match clause {
    NoOp | Static(None, None) => NoPagination
    ParamLimit(p) =>
      match dialect {
        Mssql => Top(p)
        Ansi | Oracle =>
          OffsetFetch(None, Some("FETCH FIRST " + p + " ROWS ONLY"), false)
        _ => Trailing("LIMIT " + p)
      }
    Static(Some(lim), None) =>
      match dialect {
        Mssql => Top(lim.to_string())
        Ansi | Oracle =>
          OffsetFetch(
            None,
            Some("FETCH FIRST " + lim.to_string() + " ROWS ONLY"),
            false,
          )
        _ => Trailing("LIMIT " + lim.to_string())
      }
    Static(Some(lim), Some(off)) =>
      match dialect {
        Mssql =>
          OffsetFetch(
            Some("OFFSET " + off.to_string() + " ROWS"),
            Some("FETCH NEXT " + lim.to_string() + " ROWS ONLY"),
            true,
          )
        Ansi | Oracle =>
          OffsetFetch(
            Some("OFFSET " + off.to_string() + " ROWS"),
            Some("FETCH NEXT " + lim.to_string() + " ROWS ONLY"),
            false,
          )
        _ => Trailing("LIMIT " + lim.to_string() + " OFFSET " + off.to_string())
      }
    Static(None, Some(off)) =>
      match dialect {
        Sqlite => Trailing("LIMIT -1 OFFSET " + off.to_string())
        Mysql | Clickhouse =>
          Trailing("LIMIT 18446744073709551615 OFFSET " + off.to_string())
        Snowflake => Trailing("LIMIT NULL OFFSET " + off.to_string())
        Mssql =>
          OffsetFetch(Some("OFFSET " + off.to_string() + " ROWS"), None, true)
        Ansi | Oracle =>
          OffsetFetch(Some("OFFSET " + off.to_string() + " ROWS"), None, false)
        Generic | Postgres | Duckdb | Bigquery | Redshift | Glaredb =>
          Trailing("OFFSET " + off.to_string())
      }
  }
}

///|
/// Compiled 1-based inclusive row-number filter derived directly from a partitioned `@rq.Take`
/// without converting through `LIMIT`/`OFFSET` (immune to `INT64_MAX` overflow).
priv enum PartitionTakeRange {
  /// `take 0` / `take ..0` -> `_expr_k <= 0`
  Empty
  /// `take N` / `take 1..N` (`N >= 1`) -> `_expr_k <= N`
  AtMost(Int64)
  /// `take start..end` (`start >= 2`, `end >= start`) -> `_expr_k = start` or `_expr_k BETWEEN start AND end`
  Between(Int64, Int64)
  /// `take 1..` -> all rows retained
  NoOp
  /// `take start..` (`start >= 2`) -> `_expr_k >= start`
  AtLeast(Int64)
  /// `take $param` -> `_expr_k <= $param` (raw parameter name without leading `$`)
  AtMostParam(String)
}

///|
/// Validate and evaluate a 1-based inclusive partitioned `@rq.Take` directly into a `PartitionTakeRange`.
fn eval_partition_take_range(
  take : @rq.Take,
  dialect : Dialect,
  span : @syntax.Span,
) -> Result[PartitionTakeRange, SqlError] {
  match (take.range_start, take.range_end) {
    (None, None) =>
      Err(
        SqlError::new(
          InvalidTakeRange,
          "unbounded `take` range `..` is invalid",
          span,
        ),
      )
    (None, Some(end_expr)) =>
      match end_expr.kind {
        Param(name) =>
          match validate_param_name(name, dialect, end_expr.span) {
            Ok(_) => Ok(AtMostParam(name))
            Err(e) => Err(e)
          }
        _ =>
          match eval_const_int64(end_expr) {
            Some(0L) => Ok(Empty)
            Some(n) if n > 0L => Ok(AtMost(n))
            Some(n) =>
              Err(
                SqlError::new(
                  InvalidTakeRange,
                  "`take` count cannot be negative, got \{n}",
                  end_expr.span,
                ),
              )
            None =>
              Err(
                SqlError::new(
                  UnsupportedFeature,
                  "non-static `take` end bound is not supported in SQL codegen",
                  end_expr.span,
                ),
              )
          }
      }
    (Some(start_expr), None) =>
      match start_expr.kind {
        Param(_) =>
          Err(
            SqlError::new(
              UnsupportedFeature,
              "parameterized `take` start offset is not supported in SQL codegen",
              start_expr.span,
            ),
          )
        _ =>
          match eval_const_int64(start_expr) {
            Some(1L) => Ok(NoOp)
            Some(s) if s >= 2L => Ok(AtLeast(s))
            Some(s) =>
              Err(
                SqlError::new(
                  InvalidTakeRange,
                  "`take` range start must be >= 1 (1-based inclusive), got \{s}",
                  start_expr.span,
                ),
              )
            None =>
              Err(
                SqlError::new(
                  UnsupportedFeature,
                  "non-static `take` start bound is not supported in SQL codegen",
                  start_expr.span,
                ),
              )
          }
      }
    (Some(start_expr), Some(end_expr)) => {
      match (start_expr.kind, end_expr.kind) {
        (Param(_), _) | (_, Param(_)) =>
          return Err(
            SqlError::new(
              UnsupportedFeature,
              "parameterized `take` range bounds `start..end` are not supported in SQL codegen",
              span,
            ),
          )
        _ => ()
      }
      let start_val = match eval_const_int64(start_expr) {
        Some(s) if s >= 1L => s
        Some(s) =>
          return Err(
            SqlError::new(
              InvalidTakeRange,
              "`take` range start must be >= 1 (1-based inclusive), got \{s}",
              start_expr.span,
            ),
          )
        None =>
          return Err(
            SqlError::new(
              UnsupportedFeature,
              "non-static `take` start bound is not supported in SQL codegen",
              start_expr.span,
            ),
          )
      }
      let end_val = match eval_const_int64(end_expr) {
        Some(e) if e >= 0L => e
        Some(e) =>
          return Err(
            SqlError::new(
              InvalidTakeRange,
              "`take` range end cannot be negative, got \{e}",
              end_expr.span,
            ),
          )
        None =>
          return Err(
            SqlError::new(
              UnsupportedFeature,
              "non-static `take` end bound is not supported in SQL codegen",
              end_expr.span,
            ),
          )
      }
      if start_val > end_val {
        return Err(
          SqlError::new(
            InvalidTakeRange,
            "invalid `take` range: start (\{start_val}) must be <= end (\{end_val})",
            span,
          ),
        )
      }
      if start_val == 1L {
        Ok(AtMost(end_val))
      } else {
        Ok(Between(start_val, end_val))
      }
    }
  }
}

///|
/// Build a standard `@rq.Expr` predicate on synthetic `rank_cid` for a non-`NoOp` `PartitionTakeRange`.
/// On SQLite, `AtMostParam(name)` pairs with the CTE `LIMIT` integer-validation guard and
/// coerces lossless numeric text/real values (`"1"`, `"1.0"`, `"1e1"`, `1.0`) via
/// `CAST($n + 0 AS INTEGER)` so row-number comparison matches `LIMIT $n` storage-class semantics.
fn build_partition_take_pred(
  rank_cid : Int32,
  range : PartitionTakeRange,
  dialect : Dialect,
  span : @syntax.Span,
) -> @rq.Expr {
  let rank_ref : @rq.Expr = { kind: ColumnRef(rank_cid), span, }
  let int_lit = fn(v : Int64) -> @rq.Expr {
    { kind: Literal(Int(v.to_string())), span, }
  }
  match range {
    Empty => { kind: Binary(Lte, rank_ref, int_lit(0L)), span, }
    AtMost(n) => { kind: Binary(Lte, rank_ref, int_lit(n)), span, }
    Between(lo, hi) =>
      if lo == hi {
        { kind: Binary(Eq, rank_ref, int_lit(lo)), span, }
      } else {
        {
          kind: BuiltinCall("std.in", [
            rank_ref,
            { kind: Range(Some(int_lit(lo)), Some(int_lit(hi))), span, },
          ]),
          span,
        }
      }
    AtLeast(lo) => { kind: Binary(Gte, rank_ref, int_lit(lo)), span, }
    AtMostParam(name) =>
      match dialect {
        Sqlite =>
          {
            kind: Binary(Lte, rank_ref, {
              kind: Cast(
                {
                  kind: Binary(Add, { kind: Param(name), span, }, int_lit(0L)),
                  span,
                },
                "int",
              ),
              span,
            }),
            span,
          }
        Generic
        | Postgres
        | Mysql
        | Duckdb
        | Clickhouse
        | Bigquery
        | Ansi
        | Mssql
        | Snowflake
        | Redshift
        | Glaredb
        | Oracle =>
          { kind: Binary(Lte, rank_ref, { kind: Param(name), span, }), span, }
      }
    NoOp => { kind: Binary(Gte, rank_ref, int_lit(1L)), span, }
  }
}
