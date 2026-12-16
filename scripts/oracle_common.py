#!/usr/bin/env python3
"""Shared typed result comparison, compiler invocation, and baseline loading utilities
for MoonPRQL differential and live-engine Oracle suites."""

from __future__ import annotations

from collections import deque
from dataclasses import dataclass
import datetime
from decimal import Decimal
import json
import math
import os
from pathlib import Path
import re
import shutil
import subprocess
from typing import Any, Callable
from urllib.parse import unquote, urlsplit

REPO_ROOT = Path(__file__).resolve().parent.parent
BASELINE_PATH = REPO_ROOT / "scripts" / "acceptance-baseline.json"
ORACLE_DIR = REPO_ROOT / "testdata" / "oracle"

FLOAT_ABS_TOL = Decimal("1e-9")
COMPILE_TIMEOUT_SECS = 15

ALLOWED_NUMERIC_MODES = ("strict", "compatible")
ALLOWED_SKIP_REASONS = (
    "moonprql_stricter_reject",
    "moonprql_extension",
    "prqlc_bug_or_incompatible_sql",
)


@dataclass(frozen=True)
class NormalizedTemporal:
    """Type-tagged temporal/interval value so dates/timestamps/intervals never alias plain strings."""

    kind: str
    iso: str


def load_baseline(path: Path = BASELINE_PATH) -> dict[str, Any]:
    doc = json.loads(path.read_text(encoding="utf-8"))
    if not isinstance(doc, dict):
        raise RuntimeError(f"Acceptance baseline at {path} must be a JSON object")
    return doc


def resolve_prqlc(explicit: str | None) -> Path:
    source = "--prqlc" if explicit is not None else "PRQLC_BIN"
    configured = explicit if explicit is not None else os.environ.get("PRQLC_BIN")
    if configured is not None:
        path = Path(configured).resolve()
        if not path.is_file() or not os.access(path, os.X_OK):
            raise FileNotFoundError(
                f"{source} does not point to an executable prqlc file: {configured!r}"
            )
        return path
    which = shutil.which("prqlc")
    if which:
        return Path(which).resolve()
    raise FileNotFoundError(
        "Could not locate prqlc on PATH. Pass --prqlc <path> or set PRQLC_BIN."
    )


def verify_prqlc_version(prqlc_path: Path, expected_prefix: str = "prqlc 0.13.14") -> str:
    res = subprocess.run([str(prqlc_path), "--version"], capture_output=True, text=True, check=False)
    ver_out = (res.stdout or res.stderr).strip()
    first_line = ver_out.splitlines()[0].strip() if ver_out else ""
    if res.returncode != 0 or not re.fullmatch(rf"{re.escape(expected_prefix)}(?:\s+.*)?", first_line):
        raise RuntimeError(
            f"Unexpected prqlc version at {prqlc_path}: rc={res.returncode} "
            f"output={ver_out!r} (expected {expected_prefix!r})"
        )
    return ver_out


def extract_postgres_dsn_secrets(dsn: str | None) -> list[str]:
    """Extract raw and decoded credential tokens from URI or libpq key=value PostgreSQL DSNs."""
    if not dsn:
        return []
    candidates: set[str] = set()
    stripped = dsn.strip()
    if stripped:
        candidates.add(stripped)
    candidates.add(dsn)

    # 1. URI form: postgresql://user:pass@host/db (handle malformed percent-escapes & brackets safely)
    if "://" in dsn:
        m_uri = re.search(r"://([^/\s@]*?)@", dsn)
        if m_uri:
            userinfo = m_uri.group(1)
            if ":" in userinfo:
                raw_pw = userinfo.split(":", 1)[1]
                if raw_pw:
                    candidates.add(raw_pw)
                    dec_pw = unquote(raw_pw)
                    if dec_pw:
                        candidates.add(dec_pw)
        try:
            parsed = urlsplit(dsn)
            if parsed.password:
                candidates.add(parsed.password)
                dec_pw = unquote(parsed.password)
                if dec_pw:
                    candidates.add(dec_pw)
        except ValueError:
            pass

    # 2. libpq keyword=value conninfo form (single-quoted with escapes/spaces, double-quoted, or bare)
    for m_kv in re.finditer(
        r"(?i)(?:^|\s)password\s*=\s*(?:'((?:\\.|[^'])*)'|\"((?:\\.|[^\"])*)\"|(\S+))",
        dsn,
    ):
        for grp in m_kv.groups():
            if grp:
                candidates.add(grp)
                unescaped = re.sub(r"\\(.)", r"\1", grp)
                if unescaped:
                    candidates.add(unescaped)

    return sorted((c for c in candidates if c), key=len, reverse=True)


def redact_postgres_dsn_secrets(text: str, dsn: str | None = None) -> str:
    """Scrub full DSN, extracted password variants (incl. invalid % escapes and quoted spaces), and patterns."""
    if not text:
        return text
    out = text
    for secret in extract_postgres_dsn_secrets(dsn):
        out = out.replace(secret, "***")
    out = re.sub(
        r"(?i)(password\s*=\s*)(?:'(?:\\.|[^'])*'|\"(?:\\.|[^\"])*\"|\S+)",
        r"\1***",
        out,
    )
    out = re.sub(r"(://[^/\s:@]+:)([^/\s@]+)(@)", r"\1***\3", out)
    return out


def resolve_moonprql(explicit: str | None) -> Path:
    if explicit:
        p = Path(explicit).resolve()
        if not p.is_file():
            raise FileNotFoundError(f"moonprql binary not found: {p}")
        return p
    stage_name = "moonprql.exe" if os.name == "nt" else "moonprql"
    for cand in [
        REPO_ROOT / "_build" / "cli-stage" / stage_name,
        REPO_ROOT / "_build" / "native" / "release" / "build" / "cmd" / "moonprql" / stage_name,
    ]:
        if cand.is_file():
            return cand.resolve()
    raise FileNotFoundError(
        f"moonprql release binary ({stage_name}) not found. Run `python scripts/build_cli.py` first or pass --moonprql."
    )


def run_compiler(
    cmd: list[str],
    prql_bytes: bytes,
    timeout: int = COMPILE_TIMEOUT_SECS,
) -> tuple[int, str, str]:
    res = subprocess.run(
        cmd,
        input=prql_bytes,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        timeout=timeout,
        check=False,
    )
    return (
        res.returncode,
        res.stdout.decode("utf-8", errors="replace"),
        res.stderr.decode("utf-8", errors="replace"),
    )


def compile_moonprql(
    bin_path: Path,
    source: str,
    dialect: str,
    error_json: bool = False,
    subcommand: str = "compile",
) -> tuple[int, str, str]:
    if subcommand == "compile":
        cmd = [str(bin_path), "compile", "--no-signature", "-t", dialect]
    else:
        cmd = [str(bin_path), subcommand]
    if error_json:
        cmd.extend(["--error-format", "json"])
    return run_compiler(cmd, source.encode("utf-8"))


def compile_prqlc(bin_path: Path, source: str, dialect: str) -> tuple[int, str, str]:
    cmd = [str(bin_path), "compile", "--hide-signature-comment", "-t", dialect]
    return run_compiler(cmd, source.encode("utf-8"))


def normalize_engine_value(val: Any) -> Any:
    """Normalize DB driver values into type-preserving Python values for strict comparison."""
    if val is None:
        return None
    if type(val) is bool:
        return val
    if isinstance(val, int):
        return int(val)
    if isinstance(val, float):
        return float(val)
    if isinstance(val, Decimal):
        return val
    if isinstance(val, (bytes, bytearray, memoryview)):
        return bytes(val)
    if isinstance(val, datetime.datetime):
        if val.tzinfo is not None:
            utc_val = val.astimezone(datetime.timezone.utc)
            return NormalizedTemporal("timestamptz", utc_val.isoformat())
        return NormalizedTemporal("timestamp", val.isoformat())
    if isinstance(val, datetime.date):
        return NormalizedTemporal("date", val.isoformat())
    if isinstance(val, datetime.time):
        return NormalizedTemporal("time", val.isoformat())
    if isinstance(val, datetime.timedelta):
        return NormalizedTemporal(
            "interval",
            f"{val.days}d:{val.seconds}s:{val.microseconds}us",
        )
    if type(val).__name__ == "relativedelta":
        parts = (
            f"Y={getattr(val, 'years', 0)},M={getattr(val, 'months', 0)},"
            f"D={getattr(val, 'days', 0)},h={getattr(val, 'hours', 0)},"
            f"m={getattr(val, 'minutes', 0)},s={getattr(val, 'seconds', 0)},"
            f"us={getattr(val, 'microseconds', 0)}"
        )
        return NormalizedTemporal("interval", parts)
    if isinstance(val, str):
        return val
    if isinstance(val, (list, tuple)):
        return tuple(normalize_engine_value(x) for x in val)
    if isinstance(val, dict):
        return {normalize_engine_value(k): normalize_engine_value(v) for k, v in val.items()}
    return val


def normalize_expected_value(spec: Any) -> Any:
    """Decode structured JSON expected values (including optional typed temporal tags)."""
    if isinstance(spec, dict) and "__type__" in spec and "value" in spec:
        tag = spec["__type__"]
        raw = spec["value"]
        if tag == "decimal":
            return Decimal(str(raw))
        if tag == "bytes_hex":
            return bytes.fromhex(str(raw))
        if tag in ("date", "time", "timestamp", "timestamptz", "interval"):
            return NormalizedTemporal(tag, str(raw))
        raise ValueError(f"Unknown typed expected value tag: {tag!r}")
    if isinstance(spec, dict):
        return {normalize_expected_value(k): normalize_expected_value(v) for k, v in spec.items()}
    if isinstance(spec, list):
        return tuple(normalize_expected_value(x) for x in spec)
    return spec


def normalize_rows(rows: list[tuple[Any, ...] | list[Any]]) -> list[tuple[Any, ...]]:
    return [tuple(normalize_engine_value(v) for v in row) for row in rows]


def _is_non_finite_number(v: Any) -> bool:
    if isinstance(v, float):
        return math.isnan(v) or math.isinf(v)
    if isinstance(v, Decimal):
        return v.is_nan() or v.is_infinite()
    return False


def _is_strict_int(v: Any) -> bool:
    return type(v) is int


def _is_numeric_non_bool(v: Any) -> bool:
    return type(v) is int or isinstance(v, (float, Decimal))


def validate_numeric_spec(case: dict[str, Any]) -> str:
    mode = case.get("numeric", "strict")
    if mode not in ALLOWED_NUMERIC_MODES:
        raise ValueError(f"Invalid numeric mode {mode!r}; expected one of {ALLOWED_NUMERIC_MODES}")
    if mode == "compatible":
        reason = case.get("reason")
        if not isinstance(reason, str) or not reason.strip():
            raise ValueError(
                f"Case {case.get('id', '?')!r} sets numeric='compatible' without a non-empty `reason`"
            )
    return mode


def _has_perfect_bipartite_match(n: int, edge_fn: Callable[[int, int], bool]) -> bool:
    """Iterative BFS augmenting-path maximum bipartite matching for order-independent 1-to-1 matching."""
    if n == 0:
        return True
    adj = [[j for j in range(n) if edge_fn(i, j)] for i in range(n)]
    pair_l = [-1] * n
    pair_r = [-1] * n
    for start in range(n):
        if pair_l[start] != -1:
            continue
        parent_l = [-1] * n
        visited_r = [False] * n
        queue: deque[int] = deque([start])
        found_r = -1
        while queue and found_r == -1:
            u = queue.popleft()
            for v in adj[u]:
                if visited_r[v]:
                    continue
                visited_r[v] = True
                parent_l[v] = u
                if pair_r[v] == -1:
                    found_r = v
                    break
                queue.append(pair_r[v])
        if found_r == -1:
            return False
        cur_r = found_r
        while cur_r != -1:
            u = parent_l[cur_r]
            prev_r = pair_l[u]
            pair_l[u] = cur_r
            pair_r[cur_r] = u
            cur_r = prev_r
    return True


def values_exact_equal(a: Any, b: Any, *, numeric_mode: str = "strict") -> bool:
    if a is None or b is None:
        return a is None and b is None
    if type(a) is bool or type(b) is bool:
        return type(a) is bool and type(b) is bool and a == b
    if isinstance(a, NormalizedTemporal) or isinstance(b, NormalizedTemporal):
        return isinstance(a, NormalizedTemporal) and isinstance(b, NormalizedTemporal) and a == b
    if numeric_mode == "strict":
        if _is_strict_int(a) and _is_strict_int(b):
            return a == b
        if isinstance(a, float) and isinstance(b, float):
            if _is_non_finite_number(a) or _is_non_finite_number(b):
                return False
            return Decimal(a) == Decimal(b)
        if isinstance(a, Decimal) and isinstance(b, Decimal):
            if _is_non_finite_number(a) or _is_non_finite_number(b):
                return False
            return a == b
        if _is_numeric_non_bool(a) or _is_numeric_non_bool(b):
            # Strict mode rejects cross-kind numeric comparisons (int vs float, int vs Decimal, float vs Decimal).
            return False
    else:
        if _is_numeric_non_bool(a) and _is_numeric_non_bool(b):
            if _is_non_finite_number(a) or _is_non_finite_number(b):
                return False
            da = a if isinstance(a, Decimal) else Decimal(a)
            db = b if isinstance(b, Decimal) else Decimal(b)
            return da == db
    if isinstance(a, dict) and isinstance(b, dict):
        if len(a) != len(b):
            return False
        # Order-independent typed 1-to-1 matching so `{True: 1}` != `{1: True}` and `{"flag": True}` != `{"flag": 1}`.
        a_items = list(a.items())
        b_items = list(b.items())
        return _has_perfect_bipartite_match(
            len(a_items),
            lambda i, j: values_exact_equal(a_items[i][0], b_items[j][0], numeric_mode=numeric_mode)
            and values_exact_equal(a_items[i][1], b_items[j][1], numeric_mode=numeric_mode),
        )
    if isinstance(a, tuple) and isinstance(b, tuple):
        return len(a) == len(b) and all(
            values_exact_equal(x, y, numeric_mode=numeric_mode) for x, y in zip(a, b)
        )
    if isinstance(a, bytes) and isinstance(b, bytes):
        return a == b
    return type(a) is type(b) and a == b


def values_equal(
    a: Any,
    b: Any,
    *,
    numeric_mode: str = "strict",
    float_tol: Decimal = FLOAT_ABS_TOL,
) -> bool:
    if a is None or b is None:
        return a is None and b is None
    if type(a) is bool or type(b) is bool:
        return type(a) is bool and type(b) is bool and a == b
    if isinstance(a, NormalizedTemporal) or isinstance(b, NormalizedTemporal):
        return isinstance(a, NormalizedTemporal) and isinstance(b, NormalizedTemporal) and a == b
    if numeric_mode == "strict":
        if _is_strict_int(a) and _is_strict_int(b):
            return a == b
        if isinstance(a, float) and isinstance(b, float):
            if _is_non_finite_number(a) or _is_non_finite_number(b):
                return False
            return abs(Decimal(a) - Decimal(b)) <= float_tol
        if isinstance(a, Decimal) and isinstance(b, Decimal):
            if _is_non_finite_number(a) or _is_non_finite_number(b):
                return False
            return abs(a - b) <= float_tol
        if _is_numeric_non_bool(a) or _is_numeric_non_bool(b):
            return False
    else:
        if _is_numeric_non_bool(a) and _is_numeric_non_bool(b):
            if _is_non_finite_number(a) or _is_non_finite_number(b):
                return False
            da = a if isinstance(a, Decimal) else Decimal(a)
            db = b if isinstance(b, Decimal) else Decimal(b)
            return abs(da - db) <= float_tol
    if isinstance(a, dict) and isinstance(b, dict):
        if len(a) != len(b):
            return False
        # Order-independent 1-to-1 bipartite matching so tolerant key/value matching never depends on insertion order.
        a_items = list(a.items())
        b_items = list(b.items())
        return _has_perfect_bipartite_match(
            len(a_items),
            lambda i, j: values_equal(
                a_items[i][0], b_items[j][0], numeric_mode=numeric_mode, float_tol=float_tol
            )
            and values_equal(
                a_items[i][1], b_items[j][1], numeric_mode=numeric_mode, float_tol=float_tol
            ),
        )
    if isinstance(a, tuple) and isinstance(b, tuple):
        return len(a) == len(b) and all(
            values_equal(x, y, numeric_mode=numeric_mode, float_tol=float_tol)
            for x, y in zip(a, b)
        )
    if isinstance(a, bytes) and isinstance(b, bytes):
        return a == b
    return type(a) is type(b) and a == b


def rows_exact_equal(
    r1: tuple[Any, ...],
    r2: tuple[Any, ...],
    *,
    numeric_mode: str = "strict",
) -> bool:
    return len(r1) == len(r2) and all(
        values_exact_equal(x, y, numeric_mode=numeric_mode) for x, y in zip(r1, r2)
    )


def rows_equal(
    r1: tuple[Any, ...],
    r2: tuple[Any, ...],
    *,
    numeric_mode: str = "strict",
    float_tol: Decimal = FLOAT_ABS_TOL,
) -> bool:
    return len(r1) == len(r2) and all(
        values_equal(x, y, numeric_mode=numeric_mode, float_tol=float_tol)
        for x, y in zip(r1, r2)
    )


def _hashable_value_key(v: Any) -> Any:
    if isinstance(v, Decimal):
        if v.is_nan() or v.is_infinite():
            raise TypeError("non-finite decimal")
        return (Decimal, v.normalize())
    if isinstance(v, float):
        if math.isnan(v) or math.isinf(v):
            raise TypeError("non-finite float")
        return (float, v)
    if isinstance(v, tuple):
        return (tuple, tuple(_hashable_value_key(x) for x in v))
    if isinstance(v, dict):
        items = [(_hashable_value_key(k), _hashable_value_key(val)) for k, val in v.items()]
        items.sort(key=lambda pair: repr(pair))
        return (dict, tuple(items))
    return (type(v), v)


def match_unordered_rows(
    rows_m: list[tuple[Any, ...]],
    rows_p: list[tuple[Any, ...]],
    *,
    numeric_mode: str = "strict",
    float_tol: Decimal = FLOAT_ABS_TOL,
) -> int | None:
    """Order-independent, non-recursive maximum bipartite matching (iterative BFS augmenting paths).
    Warm-starts with exact typed matches while allowing augmenting paths to reassign any
    exact match when tolerance-based cross-pairing is required (e.g. [0.0, 7.5e-10] vs [0.0, -7.5e-10]).
    Returns `None` if a perfect 1-to-1 matching exists, or the index of an unmatched row in `rows_m`."""
    n = len(rows_m)
    if n == 0:
        return None

    pair_m = [-1] * n
    pair_p = [-1] * n

    # Fast exact-match warm start (never locked — BFS augmenting paths may freely reassign!)
    exact_buckets: dict[tuple[Any, ...], deque[int]] = {}
    for j, rp in enumerate(rows_p):
        try:
            key = tuple(_hashable_value_key(v) for v in rp)
            exact_buckets.setdefault(key, deque()).append(j)
        except TypeError:
            pass
    for i, rm in enumerate(rows_m):
        try:
            key = tuple(_hashable_value_key(v) for v in rm)
            q = exact_buckets.get(key)
            if q:
                j = q.popleft()
                if rows_exact_equal(rm, rows_p[j], numeric_mode=numeric_mode):
                    pair_m[i] = j
                    pair_p[j] = i
        except TypeError:
            pass

    if all(p != -1 for p in pair_m):
        return None

    adj: list[list[int]] = [
        [
            j
            for j in range(n)
            if rows_equal(rows_m[i], rows_p[j], numeric_mode=numeric_mode, float_tol=float_tol)
        ]
        for i in range(n)
    ]

    for start in range(n):
        if pair_m[start] != -1:
            continue
        parent_m = [-1] * n
        visited_p = [False] * n
        queue: deque[int] = deque([start])
        found_p = -1
        while queue and found_p == -1:
            u = queue.popleft()
            for v in adj[u]:
                if visited_p[v]:
                    continue
                visited_p[v] = True
                parent_m[v] = u
                if pair_p[v] == -1:
                    found_p = v
                    break
                queue.append(pair_p[v])
        if found_p == -1:
            return start
        cur_p = found_p
        while cur_p != -1:
            u = parent_m[cur_p]
            prev_p = pair_m[u]
            pair_m[u] = cur_p
            pair_p[cur_p] = u
            cur_p = prev_p

    return None


def compare_result_sets(
    case_id: str,
    cols_m: list[str],
    rows_m: list[tuple[Any, ...]],
    cols_p: list[str],
    rows_p: list[tuple[Any, ...]],
    ordered: bool,
    check_column_names: bool,
    *,
    numeric_mode: str = "strict",
    float_tol: Decimal = FLOAT_ABS_TOL,
    rhs_label: str = "prqlc",
) -> str | None:
    if len(cols_m) != len(cols_p):
        return (
            f"column count mismatch: moonprql={len(cols_m)} ({cols_m}) "
            f"vs {rhs_label}={len(cols_p)} ({cols_p})"
        )
    if check_column_names and cols_m != cols_p:
        return f"column names mismatch: moonprql={cols_m} vs {rhs_label}={cols_p}"
    if len(rows_m) != len(rows_p):
        return (
            f"row count mismatch: moonprql={len(rows_m)} vs {rhs_label}={len(rows_p)}\n"
            f"  moonprql={rows_m[:5]}\n  {rhs_label}={rows_p[:5]}"
        )

    if ordered:
        for idx, (rm, rp) in enumerate(zip(rows_m, rows_p)):
            if not rows_equal(rm, rp, numeric_mode=numeric_mode, float_tol=float_tol):
                return (
                    f"ordered row #{idx} mismatch (numeric={numeric_mode}): "
                    f"moonprql={rm!r} (types={[type(x).__name__ for x in rm]}) "
                    f"vs {rhs_label}={rp!r} (types={[type(x).__name__ for x in rp]})"
                )
        return None

    bad_idx = match_unordered_rows(rows_m, rows_p, numeric_mode=numeric_mode, float_tol=float_tol)
    if bad_idx is not None:
        return (
            f"unordered row #{bad_idx} from moonprql has no valid 1-to-1 match in {rhs_label} "
            f"(numeric={numeric_mode}): row={rows_m[bad_idx]!r}\n"
            f"  moonprql={rows_m[:8]}\n  {rhs_label}={rows_p[:8]}"
        )
    return None
