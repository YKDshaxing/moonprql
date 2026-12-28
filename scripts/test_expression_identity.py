"""Deterministic PRQL grouping regression. No network or external tables by default.

Run with --cli PATH --out DIR. Add --engine duckdb or --engine postgres
(the latter requires a disposable local cluster via MP_EXPR_PORT).
"""
import argparse
import itertools
import json
import os
from pathlib import Path
import sqlite3
import subprocess
from collections import Counter

OPS = ("+", "-", "*", "/", "//", "%", "**")
LIVE = ("sqlite", "duckdb", "postgres")


def pairs():
    for parent, child in itertools.product(OPS, repeat=2):
        yield (("a", child, "b"), parent, "c")
        yield ("a", parent, ("b", child, "c"))
    for op in OPS:
        yield (("a", "+", "b"), op, ("c", "-", "d"))
        yield ("a", op, ("b", "+", ("c", "-", "d")))
        yield ((("a", "-", "b"), "+", "c"), op, "d")


def render(tree, engine=None):
    """Build fully grouped references directly from a tuple, without precedence tables."""
    if isinstance(tree, str):
        return tree
    left, op, right = tree
    a, b = render(left, engine), render(right, engine)
    if engine:
        if op == "**":
            return f"POWER({a}, {b})"
        if op == "//":
            if engine == "postgres":
                return f"CAST(DIV(CAST({a} AS numeric), CAST({b} AS numeric)) AS bigint)"
            if engine == "duckdb":
                # Pair fixtures contain small numbers. Use ordinary division
                # here to avoid sharing the implementation's // overload.
                return f"CAST(TRUNC({a} / {b}) AS bigint)"
            return f"CAST(({a} / {b}) AS integer)"
        if op == "/" and engine != "duckdb":
            a = f"CAST({a} AS {'REAL' if engine == 'sqlite' else 'double precision'})"
    return f"({a} {op} {b})"


def compile_sql(cli, target, src, *flags):
    return subprocess.run(
        [cli, "compile", "-t", target, "--no-signature", *flags, "-"],
        input=src, text=True, encoding="utf8", capture_output=True, timeout=15
    )


def observe(db, sql):
    try:
        cur = db.execute(sql)
        rows = cur.fetchall()
        return dict(columns=[c[0] for c in cur.description],
                    types=[str(c[1]) for c in cur.description],
                    rows=[[[type(v).__name__, repr(v), v.hex() if type(v) is float else None]
                           for v in row] for row in rows])
    except Exception as exc:
        return dict(error=str(exc), kind=type(exc).__name__)


def compare(ref, got, ordered):
    if "error" in ref:
        return "REFERENCE_UNAVAILABLE"
    if "error" in got:
        return "SQL_RUNTIME_ERROR"
    if ref["columns"] != got["columns"]:
        return "WRONG_COLUMN"
    a, b = ref["rows"], got["rows"]
    if len(a) != len(b):
        return "WRONG_ROW_COUNT"
    if ref["types"] != got["types"]:
        return "WRONG_TYPE"
    if Counter(map(str, a)) == Counter(map(str, b)):
        return "WRONG_ROW_ORDER" if ordered and a != b else "MATCH"
    if not ordered:
        a, b = sorted(a, key=str), sorted(b, key=str)
    for row, other in zip(a, b):
        for x, y in zip(row, other):
            if x[0] != y[0]:
                return "WRONG_NULL" if "NoneType" in (x[0], y[0]) else "WRONG_TYPE"
    return "WRONG_VALUE"


def cases():
    e = "a + (b - a)"
    for op, sqlop in [("==", "="), (">", ">")]:
        yield "filter"+op, f"from t | filter ({e}) {op} b | select id", f"select id from t where ({e}) {sqlop} b"
    for label, expr, sql in [
        ("add", e, e), ("plus", "a + (b + c)", "a + (b + c)"),
        ("neg", "-(-a)", "-(-a)"), ("mul", "a * (b * c)", "a * (b * c)"),
        ("sign", "-(+a)", "-(+a)"), ("nested", "-((a+b)*c)", "-((a+b)*c)"),
        ("cmp", "(a > b) == (b > c)", "(a>b)=(b>c)"),
        ("not", "!(a>b || b>c)", "not ((a>b) or (b>c))"),
        ("null", "(a == null) || b > c", "(a is null) or (b>c)"),
        ("coalesce", "a ?? (b ?? c)", "coalesce(a,coalesce(b,c))"),
        ("s", 's"2 * {a + b}"', "2*(a+b)"), ("signed", 's"1-{-a}"', "1-(-a)"),
        ("format", 's"2 * {a + b:foo}"', "2*(a+b)"),
        ("case", f"case [a > 0 => {e}, true => c]", f"case when a>0 then {e} else c end"),
        ("between", f"({e} | in 1..3)", f"({e}) between 1 and 3"),
        ("in", f"({e} | in [1,2])", f"({e}) in (1,2)"),
    ]:
        yield label, f"from t | select {{id,z={expr}}}", f"select id,{sql} as z from t"
    for name, src in [
        ("derive", f"from t | derive {{z={e}}} | select {{id,z}}"),
        ("inline", "from t | derive {v=b-a} | select {id,z=a+v}"),
        ("udf", "let f = x y -> x + (y - x)\nfrom t | select {id,z=f a b}"),
        ("cte", f"from t | sort id | take 4 | select {{id,z={e}}}"),
    ]:
        yield name, src, f"select id,{e} as z from t" + (" order by id limit 4" if name == "cte" else "")
    yield "order", f"from t | sort {{({e}),id}} | select id", f"select id from t order by {e},id"
    yield "group", f"from t | group {{z={e}}} (aggregate {{n=count this}})", f"select {e} as z,count(*) as n from t group by {e}"
    yield "agg", f"from t | aggregate {{z=max ({e})}}", f"select max({e}) as z from t"
    yield "window", f"from t | window sort:id (derive {{z=lag 1 ({e})}}) | select {{id,z}}", f"select id,lag({e},1) over(order by id) as z from t"
    yield "join", "from t | join u (t.a + (t.b - t.a) == u.k) | select {t.id}", f"select t.id from t join u on {e}=u.k"
    yield "after", f"from t | derive {{z={e}}} | filter z == b | select id", f"select id from t where {e}=b"


def runtime(args, engine):
    if engine == "sqlite":
        db = sqlite3.connect(":memory:")
    elif engine == "duckdb":
        import duckdb
        db = duckdb.connect()
    else:
        import psycopg
        db = psycopg.connect(host="127.0.0.1", port=int(os.environ["MP_EXPR_PORT"]),
                             user="postgres", dbname="postgres", autocommit=True, prepare_threshold=None)
    records = []

    def run(label, src, ref, ordered=False):
        expected = observe(db, ref)
        for mode in [[], ["--compact"]]:
            r = compile_sql(args.cli, engine, src, *mode)
            got = observe(db, r.stdout) if not r.returncode else dict(error=r.stderr)
            status = compare(expected, got, ordered) if not r.returncode else "WRONG_REJECT"
            records.append(dict(id=label, dialect=engine, compact=bool(mode), prql=src,
                                schema=ddl, input_rows=values, reference_sql=ref,
                                reference_result=expected, sql=r.stdout, result=got, status=status))

    db.execute("create temp table u(k int)")
    db.execute("insert into u values(1),(2),(2)")
    for kind, values in [
        ("float", "(1,0.1,0.2,0.3),(2,1.0,0.1,0.01),(3,100,0.01,-0.1),(4,10,0.1,1.0)"),
        ("scale", "(1,1e20,-1e20,1),(2,1e-10,1e10,1),(3,null,2,3),(4,1,null,2),(5,1,null,2)"),
        ("empty", ""),
        ("decimal", "(1,0.10,0.20,0.30),(2,999999.99,0.01,1)"),
    ]:
        typ = "decimal(16,4)" if kind == "decimal" else "double precision"
        ddl = f"create temp table t(id int,a {typ},b {typ},c {typ})"
        db.execute(ddl)
        if values:
            db.execute("insert into t values "+values)
        for label, src, ref in cases():
            run(kind+"-"+label, src, ref, label == "order")
        if engine == "duckdb" and kind == "float":
            db.execute("delete from t")
            values = "(1,4.5,2,0),(2,-4.5,2,0),(3,5.9,2,0)"
            db.execute("insert into t values "+values)
            run("dynamic-div", "from t | select {id,z=a // b}", "select id,cast(trunc(a/b) as bigint) as z from t")
            run("dynamic-filter", "from t | filter a // b == 2 | select id", "select id from t where trunc(a/b)=2")
        db.execute("drop table t")
    ddl = "create temp table t(id int,a bigint,b bigint,c bigint,d bigint)"
    db.execute(ddl)
    values = "(1,5,3,2,1),(2,2,3,2,1),(3,2,3,2,1),(4,null,2,2,1)"
    db.execute("insert into t values "+values)
    for i, tree in enumerate(pairs()):
        # PostgreSQL rejects floating-point % and has no implicit
        # double -> numeric DIV. Only include well-typed combinations.
        if engine == "postgres" and "%" in str(tree) and ("/" in str(tree) or "**" in str(tree)):
            continue
        run(f"pair-{i}", f"from t | select {{id,z={render(tree)}}}",
            f"select id,{render(tree,engine)} as z from t")
    db.execute("delete from t")
    ints = [-10,-3,-2,-1,0,1,2,3,7,10,2147483647,2147483648,-2147483648,
            9007199254740991,9007199254740992,9007199254740993,
            9223372036854775806,9223372036854775807,-9223372036854775808]
    values = ",".join(f"({i},{x},{1 if x>=0 else -1},1,0)" for i,x in enumerate(ints))
    db.execute("insert into t values "+values)
    run("bounds", "from t | select {id,z=a + (b - a)}", "select id,a+(b-a) as z from t")
    run("precision", "from t | select {id,z=a // c}", "select id,a as z from t")
    if engine == "sqlite":
        run("zero", "from t | select {id,z=a / d}", "select id,cast(a as real)/d as z from t")
    db.close()
    return records

def arithmetic_tree(sql):
    """Read the subset emitted for pairs(), preserving left folds inside SQL wrappers."""
    import re
    tokens = re.findall(r"//|[A-Za-z_0-9]+|[^\s]", sql.replace('"', '').replace(chr(96), ''))
    pos = 0

    def take():
        nonlocal pos
        token = tokens[pos]
        pos += 1
        return token

    def parse(minimum=1):
        token = take()
        if token == "(":
            node = parse()
            assert take() == ")"
        elif token in ("a", "b", "c", "d", "0"):
            node = token
        else:
            assert take() == "(", token
            node = parse()
            if token == "CAST":
                assert take() == "AS"
                while tokens[pos] != ")":
                    take()
            elif token != "TRUNC":
                assert take() == ","
                node = node, {"DIV": "//", "intDiv": "//", "MOD": "%", "POWER": "**"}[token], parse()
            assert take() == ")"
        while pos < len(tokens):
            op = tokens[pos]
            strength = 1 if op in ("+", "-") else 2 if op in ("*", "/", "//", "DIV", "%") else 0
            if strength < minimum:
                break
            take()
            node = node, "//" if op == "DIV" else op, parse(strength + 1)
        return node

    result = parse()
    assert pos == len(tokens)
    return result


def grouping(tree, target):
    if isinstance(tree, str):
        return tree
    a, op, b = tree
    left, right = grouping(a, target), grouping(b, target)
    if op == "//":
        if target == "ansi":
            left = left, "-", (left, "%", right)
            op = "/"
        elif target not in ("mysql", "duckdb", "clickhouse", "postgres", "bigquery"):
            op = "/"
        elif target == "bigquery" and any(x in str(tree) for x in ("'/'", "'**'")):
            op = "/"
    return left, op, right


def matrix(args):
    import re
    targets = subprocess.check_output([args.cli, "targets"], text=True).split()
    assert len(set(targets)) == len(targets) == 13
    records = []
    for dialect in targets:
        t = dialect.split(".")[1]
        for i, tree in enumerate(pairs()):
            src = f"from t | select {{z={render(tree)}}}"
            r = compile_sql(args.cli, dialect, src, "--compact")
            status = "WRONG_REJECT" if r.returncode else "STATIC_VERIFIED"
            if not r.returncode:
                sql = r.stdout.strip().replace('"', '').replace(chr(96), '')
                expr = sql.removeprefix("SELECT ").removesuffix(" AS z FROM t")
                if t == "ansi" and "CASE WHEN" in expr:
                    # Extract three instances of the quotient and check each separately.
                    expr = re.sub(r"CAST\(CASE WHEN (.*?) < 0 THEN CEIL\(\1\) ELSE FLOOR\(\1\) END AS BIGINT\)", r"(\1)", expr)
                    expected = grouping(tree, "generic")
                else:
                    expected = grouping(tree, t)
                try:
                    if (arithmetic_tree(expr) != expected or
                            ("//" in str(tree) and t == "duckdb" and "CAST(TRUNC(" not in expr)):
                        status = "WRONG_TREE"
                except (IndexError, KeyError, AssertionError):
                    status = "HARNESS_ERROR"
            records.append(dict(id=f"pair-{i}", tree=tree, dialect=t, prql=src,
                                sql=r.stdout, error=r.stderr, status=status))
        for label, expr, want in [
            ("not", "!(a && b)", "NOT ("), ("null", "(a == null) || b", "IS NULL"),
            ("logic", "a && (b || c)", "AND ("), ("compare", "(a>b) == (c>d)", " > "),
            ("coalesce", "a + (b ?? c)", "COALESCE("), ("sign", "-(-a)", "-(-a)"),
            ("s", 's"2 * {a + b}"', "2 * (a + b)"), ("f", 'f"x{a + (b - c)}"', "a + (b - c)"),
            ("in", "(a + (b - c) | in [1,2])", " IN "),
            ("between", "(a + (b - c) | in 1..3)", " BETWEEN "),
            ("date", "dt + 2days", ""), ("regex", 'a ~= "x"', ""),
            ("cast", "(a + (b - c) | as float)", "CAST("),
            ("function", "math.abs (a + (b - c))", "ABS("),
            ("window", "lag 1 (a + (b - c))", "LAG("),
            ("agg", "sum (a + (b - c))", "SUM("),
        ]:
            src = f"from t | select {{z={expr}}}"
            if label == "date":
                want = {"mysql": "DATE_ADD(", "mssql": "DATEADD("}.get(t, "INTERVAL")
            if label == "regex":
                want = {"mysql": "REGEXP_LIKE(", "duckdb": "REGEXP_MATCHES(", "clickhouse": "match(",
                        "bigquery": "REGEXP_CONTAINS(", "ansi": "REGEXP(", "snowflake": "REGEXP_INSTR(",
                        "oracle": "REGEXP_LIKE("}.get(t, " ~ ")
            if label == "window":
                if t == "clickhouse":
                    want = "lagInFrame(toNullable(a + (b - c)), 1, NULL) OVER (ORDER BY id ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING)"
                src = f"from t | window sort:id (derive {{z={expr}}}) | select z"
            if label == "agg":
                src = f"from t | aggregate {{z={expr}}}"
            r = compile_sql(args.cli, dialect, src, "--compact")
            unsupported = (label == "regex" and t in ("sqlite", "mssql")) or (label == "date" and t == "sqlite")
            sql = r.stdout.replace('"', '').replace(chr(96), '')
            if unsupported:
                status = "DIALECT_UNSUPPORTED" if r.returncode and "unsupported_feature" in r.stderr else "WRONG_ACCEPT"
            elif r.returncode:
                status = "WRONG_REJECT"
            elif want not in sql or ("b - c" in src and "a + (b - c)" not in sql):
                status = "WRONG_TREE"
            else:
                status = "STATIC_VERIFIED"
            records.append(dict(id=label, dialect=t, prql=src, sql=r.stdout, error=r.stderr, status=status))
    return records


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--cli", required=True)
    ap.add_argument("--out", type=Path, required=True)
    ap.add_argument("--engine", choices=(*LIVE, "static"), default="sqlite")
    args = ap.parse_args()
    records = matrix(args) if args.engine == "static" else runtime(args, args.engine)
    args.out.mkdir(parents=True, exist_ok=True)
    (args.out / (args.engine + "_results.json")).write_text(json.dumps(records), encoding="utf-8")
    counts = Counter(x["status"] for x in records)
    print(args.engine, counts)
    if counts["MATCH"] + counts["STATIC_VERIFIED"] + counts["DIALECT_UNSUPPORTED"] != len(records):
        raise SystemExit(1)


if __name__ == "__main__":
    main()
