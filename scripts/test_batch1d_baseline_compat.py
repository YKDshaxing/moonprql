#!/usr/bin/env python3
"""Batch 1D compatibility verification for frozen Batch 1A/1B/1C acceptance.

This adapter never edits frozen verifiers, frozen baselines, historical CLIs or
historical reports.  It verifies the exact authorized drift caused by Batch 1D
(open-relation overwrite safety) and the superseded Batch 1C compatibility
assertions, using the reports produced by those frozen verifiers plus a small
number of direct CLI checks for the replaced open-empty-catalog expectations.

Round 2 hardening (NB01):
  * every consumed report must carry the same CLI SHA256 as the CLI on disk;
  * report formats, complete stable ID sets, duplicate/missing IDs and
    summary-vs-detail consistency are recomputed from the raw records;
  * diagnostics must carry the expected code, target dialect and field name
    (a correct code with a mutated field name is rejected);
  * diagnostic paths must not also emit executable SQL;
  * WITH_SCHEMA / WITHOUT_SCHEMA records must not be swapped;
  * the script runs built-in negative mutation self-checks (zeroed CLI SHA,
    deleted B03C-CTAS result, wrong diagnostic field) and requires every
    mutation to be detected.

All write paths default to `_build/batch1d-r2-*` and the script refuses to
overwrite a non-`batch1d-r2-*` existing report file.
"""
from __future__ import annotations

import argparse
import copy
import hashlib
import json
import re
import sqlite3
import subprocess
import sys
from collections import Counter
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parent.parent
BASELINE_PATH = ROOT / "testdata" / "semantic-contracts" / "batch1a-known-failures.json"
FROZEN_BASELINE_SHA256 = "8f7f0bb1977566166900e454cecfa26f9ce4f84858901c41ed14727e21970584"
HIST_1C_FINAL = ROOT / "_build" / "cli-batch1c-r2-final" / "moonprql.exe"
HIST_1C_FINAL_SHA = "5077b807c9907b47e91c7a8490627f1baee6932347522424a37c7b6d3b53bf61"
HIST_1C_ROUND1 = ROOT / "_build" / "cli-batch1c" / "moonprql.exe"
HIST_1C_ROUND1_SHA = "7be80b9cdb2584a9f44c58bd7e770bb887b0ef610722cb373e94d4ef264e2236"
DIALECT_TARGETS = (
    "sql.generic", "sql.sqlite", "sql.postgres", "sql.mysql", "sql.duckdb",
    "sql.clickhouse", "sql.bigquery", "sql.ansi", "sql.mssql", "sql.snowflake",
    "sql.redshift", "sql.glaredb", "sql.oracle",
)
B03_NEW_IDS = {
    "D1-OPEN-T05-C02-VIEW",
    "D1-OPEN-T05-C02-CTAS",
    "D1-OPEN-T08-C02-VIEW",
    "D1-OPEN-T08-C02-CTAS",
}
EMPTY_CATALOG_REPLACED_IDS = {
    "DIAG-EMPTY-CATALOG-VALID",
    "DIAG-EMPTY-CATALOG-EQUIVALENT",
    "J-R06-EMPTY-CATALOG",
}
FULL_T_SCHEMA = '{"tables":[{"path":["t"],"columns":["id","amount","dept"]}]}'
T05_D1_SRC = (
    "from t\nderive {\n  amount = case [\n    amount > 5 => 8,\n    true => 2\n  ]\n}\n"
)
T08_D1_SRC = "from t\nsort id\nderive {amount = lag 1 amount}\nfilter id > 0\n"
OPEN_OVERWRITE_SRC = "from t\nderive {amount = amount * 2}\n"

# Frozen 81 historical OPEN_UNKNOWN_DOCUMENTED IDs from Batch 1D Round 1.
HISTORICAL_OPEN_UNKNOWN_IDS = frozenset("""
B03C-CTAS B03C-MID-CTAS B03C-MID-VIEW B03C-VIEW
B03D-INNER-CTAS B03D-INNER-MID-CTAS B03D-INNER-MID-VIEW B03D-INNER-VIEW
B03D-LEFT-CTAS B03D-LEFT-MID-CTAS B03D-LEFT-MID-VIEW B03D-LEFT-VIEW
D0-OPEN-T02-C01-CTAS D0-OPEN-T02-C01-VIEW D0-OPEN-T02-C02-CTAS D0-OPEN-T02-C02-VIEW
D0-OPEN-T02-C03-CTAS D0-OPEN-T02-C03-VIEW D0-OPEN-T02-C04-CTAS D0-OPEN-T02-C04-VIEW
D0-OPEN-T02-C05-CTAS D0-OPEN-T02-C05-VIEW
D0-OPEN-T06-C01-CTAS D0-OPEN-T06-C01-VIEW D0-OPEN-T06-C02-CTAS D0-OPEN-T06-C02-VIEW
D0-OPEN-T06-C03-CTAS D0-OPEN-T06-C03-VIEW D0-OPEN-T06-C04-CTAS D0-OPEN-T06-C04-VIEW
D0-OPEN-T06-C05-CTAS D0-OPEN-T06-C05-VIEW
D0-OPEN-T07-C01-CTAS D0-OPEN-T07-C01-VIEW D0-OPEN-T07-C02-CTAS D0-OPEN-T07-C02-VIEW
D0-OPEN-T07-C03-CTAS D0-OPEN-T07-C03-VIEW D0-OPEN-T07-C04-CTAS D0-OPEN-T07-C04-VIEW
D0-OPEN-T07-C05-CTAS D0-OPEN-T07-C05-VIEW
D1-OPEN-T02-C01-CTAS D1-OPEN-T02-C01-VIEW D1-OPEN-T02-C02-CTAS D1-OPEN-T02-C02-VIEW
D1-OPEN-T02-C03-CTAS D1-OPEN-T02-C03-VIEW D1-OPEN-T02-C04-CTAS D1-OPEN-T02-C04-VIEW
D1-OPEN-T02-C05-CTAS D1-OPEN-T02-C05-VIEW
D1-OPEN-T06-C01-CTAS D1-OPEN-T06-C01-VIEW
D1-OPEN-T06-C03-CTAS D1-OPEN-T06-C03-VIEW D1-OPEN-T06-C04-CTAS D1-OPEN-T06-C04-VIEW
D1-OPEN-T06-C05-CTAS D1-OPEN-T06-C05-VIEW
D1-OPEN-T07-C01-CTAS D1-OPEN-T07-C01-VIEW
D1-OPEN-T07-C03-CTAS D1-OPEN-T07-C03-VIEW D1-OPEN-T07-C04-CTAS D1-OPEN-T07-C04-VIEW
D1-OPEN-T07-C05-CTAS D1-OPEN-T07-C05-VIEW
LINEAGE-AGREE-JOIN
MID-D0-OPEN-T02-CTAS MID-D0-OPEN-T02-VIEW MID-D0-OPEN-T06-CTAS MID-D0-OPEN-T06-VIEW
MID-D0-OPEN-T07-CTAS MID-D0-OPEN-T07-VIEW
MID-D1-OPEN-T02-CTAS MID-D1-OPEN-T02-VIEW MID-D1-OPEN-T06-CTAS MID-D1-OPEN-T06-VIEW
MID-D1-OPEN-T07-CTAS MID-D1-OPEN-T07-VIEW
""".split())

PROTECTED_REPORT_NAMES = {
    "batch1d-open-identity-report.json",
    "batch1d-baseline-compat.json",
    "batch1d-b1c-baseline-compat.json",
    "batch1d-b1a-baseline.json",
    "batch1d-b1b-schema-default.json",
    "batch1d-b1b-closure.json",
    "batch1d-b1c-identifier.json",
    "batch1d-b1c-round2.json",
    "batch1c-r2-baseline-compat.json",
}


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def load_json(path: Path) -> dict[str, Any]:
    return json.loads(path.read_text(encoding="utf-8"))


def run_cli(
    cli: Path,
    source: str,
    *,
    schema: str | None = None,
    target: str = "sql.sqlite",
) -> dict[str, Any]:
    argv = [str(cli), "compile", "--target", target, "--no-signature", "--error-format", "json"]
    if schema is not None:
        argv += ["--schema-json", schema]
    proc = subprocess.run(
        argv, input=source, text=True, capture_output=True, encoding="utf-8", check=False
    )
    diag = None
    diag_error = None
    if proc.stderr.strip():
        try:
            first = proc.stderr.strip().splitlines()[0]
            parsed = json.loads(first)
            if isinstance(parsed, dict):
                diag = parsed
            else:
                diag_error = "diagnostic JSON not an object"
        except json.JSONDecodeError as exc:
            diag_error = f"diagnostic JSON parse failed: {exc}"
    return {
        "argv": argv,
        "rc": proc.returncode,
        "stdout": proc.stdout,
        "stderr": proc.stderr,
        "diag": diag,
        "diag_error": diag_error,
        "code": diag.get("code") if isinstance(diag, dict) else None,
    }


def _mk(cid: str, ok: bool, detail: str, evidence: Any = None) -> dict[str, Any]:
    rec: dict[str, Any] = {"id": cid, "ok": bool(ok), "detail": detail}
    if evidence is not None:
        rec["evidence"] = evidence
    return rec


def expected_b03_field(case_id: str) -> str:
    return "r" if case_id.startswith("B03B-") else "amount"


def frozen_baseline_sets() -> tuple[set[str], set[str]]:
    baseline = load_json(BASELINE_PATH)
    b03 = {str(k["case_id"]) for k in baseline["known_failures"] if k["defect"] == "B03"}
    b04 = {str(k["case_id"]) for k in baseline["known_failures"] if k["defect"] == "B04"}
    return b03, b04


def _stable_inventory_ids() -> set[str]:
    sys.path.insert(0, str(ROOT / "scripts"))
    try:
        import test_sqlite_column_identity as col  # type: ignore
    finally:
        try:
            sys.path.remove(str(ROOT / "scripts"))
        except ValueError:
            pass
    return set(col.static_inventory().keys())


def check_cli_sha_alignment(identity_map: dict[str, Any], actual_sha: str | None) -> list[str]:
    """Return errors when any consumed report identity differs from actual CLI SHA."""
    errors: list[str] = []
    if not isinstance(actual_sha, str) or not re.fullmatch(r"[0-9a-f]{64}", actual_sha):
        return [f"candidate CLI SHA256 is missing/invalid: {actual_sha!r}"]
    for label, sha in identity_map.items():
        if not isinstance(sha, str) or not re.fullmatch(r"[0-9a-f]{64}", sha):
            errors.append(f"{label}: missing/invalid CLI SHA256 {sha!r}")
        elif sha != actual_sha:
            errors.append(f"{label}: CLI SHA256 {sha} != candidate {actual_sha}")
    return errors


def check_ledger_ids(entries: Any, expected_ids: set[str]) -> list[str]:
    errors: list[str] = []
    if not isinstance(entries, list):
        return ["entries is not a list"]
    ids: list[str] = []
    for idx, entry in enumerate(entries):
        if not isinstance(entry, dict):
            errors.append(f"entry[{idx}] is not an object")
            continue
        cid = entry.get("case_id")
        if not isinstance(cid, str) or not cid:
            errors.append(f"entry[{idx}] has invalid case_id {cid!r}")
            continue
        ids.append(cid)
    dup = sorted(k for k, v in Counter(ids).items() if v > 1)
    missing = sorted(expected_ids - set(ids))
    extra = sorted(set(ids) - expected_ids)
    if dup:
        errors.append(f"duplicate case_id(s): {dup[:10]}")
    if missing:
        errors.append(f"missing case_id(s) ({len(missing)}): {missing[:10]}")
    if extra:
        errors.append(f"unexpected case_id(s) ({len(extra)}): {extra[:10]}")
    return errors


def _extract_diag(obj: Any) -> tuple[dict[str, Any] | None, str | None]:
    if not isinstance(obj, dict):
        return None, "record is not an object"
    if isinstance(obj.get("diag"), dict):
        return obj["diag"], None
    if isinstance(obj.get("message"), str) and isinstance(obj.get("code"), str):
        return obj, None
    stderr = obj.get("stderr")
    if isinstance(stderr, str) and stderr.strip():
        try:
            doc = json.loads(stderr.strip().splitlines()[0])
            if isinstance(doc, dict):
                return doc, None
            return None, "diagnostic JSON is not an object"
        except Exception as exc:  # noqa: BLE001
            return None, f"diagnostic JSON parse failed: {exc}"
    return None, "missing structured diagnostic"


def check_unproven_diag(
    obj: Any,
    *,
    target: str = "sql.sqlite",
    expect_wildcards: tuple[str, ...] = (),
    expected_named: str | None = None,
) -> list[str]:
    errors: list[str] = []
    diag, derr = _extract_diag(obj)
    if derr:
        return [derr]
    assert diag is not None
    if isinstance(obj, dict) and "sql" in obj and isinstance(obj["sql"], str) and obj["sql"].strip():
        errors.append("unproven_open_output diagnostic must not emit executable SQL")
    if isinstance(obj, dict) and obj.get("rc") not in (None, 1):
        errors.append(f"unproven_open_output expected rc=1 got {obj.get('rc')!r}")
    if diag.get("code") != "unproven_open_output":
        errors.append(f"diag code {diag.get('code')!r} != 'unproven_open_output'")
    msg = str(diag.get("message") or "")
    hint = str(diag.get("hint") or "")
    if "cannot prove output name uniqueness" not in msg:
        errors.append("message does not state inability to prove output name uniqueness")
    if "strict open-output mode" not in msg:
        errors.append("message does not identify strict open-output mode")
    if f"target {target}" not in msg:
        errors.append(f"message does not name target {target}")
    if (
        "may contain a hidden field that collides" not in msg
        and "may expose hidden columns with the same name" not in msg
    ):
        errors.append("message does not describe a possible hidden-field collision")
    if "cannot safely overwrite" in msg:
        errors.append("message misstates unproven collision as a confirmed overwrite")
    if "--schema-json" not in hint or "--strict-open-outputs" not in hint:
        errors.append("hint does not offer schema/projection/disable-strict resolution")
    span = diag.get("span")
    if not (
        isinstance(span, dict)
        and isinstance(span.get("start"), int)
        and isinstance(span.get("end"), int)
        and 0 <= span["start"] <= span["end"]
    ):
        errors.append(f"malformed diagnostic span: {span!r}")
    for wc in expect_wildcards:
        if wc not in msg:
            errors.append(f"message does not name open wildcard {wc!r}")
    if expected_named is not None and f"'{expected_named}'" not in msg:
        errors.append(f"message does not name explicit output column {expected_named!r}")
    return errors


def check_required_diag(
    obj: Any,
    *,
    code: str,
    target: str = "sql.sqlite",
    field: str | None = None,
    names: tuple[str, ...] = (),
) -> list[str]:
    errors: list[str] = []
    diag, derr = _extract_diag(obj)
    if derr:
        return [derr]
    assert diag is not None
    if isinstance(obj, dict) and "sql" in obj and isinstance(obj["sql"], str) and obj["sql"].strip():
        errors.append(f"{code} diagnostic must not emit executable SQL")
    if isinstance(obj, dict) and obj.get("rc") not in (None, 1):
        errors.append(f"{code} expected rc=1 got {obj.get('rc')!r}")
    if diag.get("code") != code:
        errors.append(f"diag code {diag.get('code')!r} != {code!r}")
    msg = str(diag.get("message") or "")
    hint = str(diag.get("hint") or "")
    span = diag.get("span")
    if not msg.strip():
        errors.append("message missing/empty")
    if not hint.strip():
        errors.append("hint missing/empty")
    if not (
        isinstance(span, dict)
        and isinstance(span.get("start"), int)
        and isinstance(span.get("end"), int)
        and 0 <= span["start"] <= span["end"]
    ):
        errors.append(f"malformed diagnostic span: {span!r}")
    if code == "schema_required_for_overwrite":
        if field is not None and f"field '{field}'" not in msg:
            errors.append(f"message does not name overwritten field {field!r}")
        if f"target {target}" not in msg:
            errors.append(f"message does not name target {target!r}")
        if "cannot safely overwrite" not in msg:
            errors.append("message lacks overwrite wording")
        if "--schema-json" not in hint:
            errors.append("hint does not mention --schema-json")
    elif code == "target_identifier_collision":
        if target == "sql.sqlite" and "SQLite" not in msg:
            errors.append("collision message does not mention SQLite")
        if f"target {target}" not in msg:
            errors.append(f"message does not name target {target!r}")
        for name in names:
            if f"'{name}'" not in msg:
                errors.append(f"collision message does not name {name!r}")
        if "rename" not in hint.lower():
            errors.append("collision hint does not suggest renaming")
    elif code in ("duplicate_column", "ambiguous_column"):
        if "column" not in msg.lower():
            errors.append(f"{code} message does not describe column issue")
    return errors


def validate_b03_document(
    b03_doc: Any,
    cli_sha: str | None,
    baseline_b03_ids: set[str],
) -> list[dict[str, Any]]:
    checks: list[dict[str, Any]] = []
    if not isinstance(b03_doc, dict) or not isinstance(b03_doc.get("metadata"), dict):
        checks.append(_mk("B03-REPORT-FORMAT", False, "missing/invalid B03 report metadata"))
        return checks
    meta = b03_doc["metadata"]
    entries_raw = (b03_doc.get("b03_ledger") or {}).get("entries")
    entries = entries_raw if isinstance(entries_raw, list) else []
    required_meta = (
        "batch", "script_sha256", "cli_sha256", "cli_exists", "sqlite_version",
        "baseline_path", "baseline_sha256",
    )
    fmt_errs = [f"metadata.{k} missing" for k in required_meta if k not in meta]
    if meta.get("cli_exists") is not True:
        fmt_errs.append("metadata.cli_exists is not true")
    if not isinstance(entries_raw, list) or not entries_raw:
        fmt_errs.append("b03_ledger.entries missing/empty")
    b03_summary_obj = (b03_doc.get("b03_ledger") or {}).get("summary")
    if not isinstance(b03_summary_obj, dict):
        fmt_errs.append("b03_ledger.summary missing")
    if "UNPROVEN_OPEN_OUTPUT_CORRECT" not in (b03_doc.get("classification_vocabulary") or []):
        fmt_errs.append("classification_vocabulary missing UNPROVEN_OPEN_OUTPUT_CORRECT")
    checks.append(_mk(
        "B03-REPORT-FORMAT", not fmt_errs,
        "B03 report has required metadata/ledger/summary fields" if not fmt_errs else "; ".join(fmt_errs),
        {"errors": fmt_errs},
    ))
    sha_errs = check_cli_sha_alignment({"B03.metadata.cli_sha256": meta.get("cli_sha256")}, cli_sha)
    checks.append(_mk(
        "B03-CLI-SHA-MATCH", not sha_errs,
        f"B03 report cli_sha256={meta.get('cli_sha256')} candidate={cli_sha}" if not sha_errs else "; ".join(sha_errs),
        {"errors": sha_errs},
    ))
    base_ok = (
        isinstance(meta.get("baseline_sha256"), str)
        and meta.get("baseline_sha256") == FROZEN_BASELINE_SHA256
        and BASELINE_PATH.is_file()
        and sha256_file(BASELINE_PATH) == FROZEN_BASELINE_SHA256
    )
    checks.append(_mk(
        "B03-FROZEN-BASELINE-IDENTITY", base_ok,
        f"baseline sha256={meta.get('baseline_sha256')} frozen={FROZEN_BASELINE_SHA256}",
        {"metadata_baseline_sha256": meta.get("baseline_sha256")},
    ))
    id_errs = check_ledger_ids(entries, baseline_b03_ids)
    checks.append(_mk(
        "B03-LEDGER-IDS-COMPLETE", not id_errs,
        f"B03 ledger IDs complete/unique ({len(entries)} entries, expected {len(baseline_b03_ids)})"
        if not id_errs else "; ".join(id_errs),
        {"errors": id_errs},
    ))
    if not entries:
        checks.append(_mk("B03-MODE-INTEGRITY", False, "no ledger entries to validate"))
        checks.append(_mk("B03-SUMMARY-RECOMPUTED", False, "no ledger entries to recompute"))
        checks.append(_mk("B03-DIAGNOSTICS-FIELD-TARGET", False, "no ledger entries to validate"))
        checks.append(_mk("B03-WITH-WITHOUT-NOT-SWAPPED", False, "no ledger entries to validate"))
        checks.append(_mk("B03-STRICT-NO-SILENT-WRONG", False, "no ledger entries to validate"))
        checks.append(_mk("B03-OPEN-EVIDENCE-POSITIVE", False, "no ledger entries to validate"))
        return checks

    mode_names = (
        "WITHOUT_SCHEMA_DEFAULT", "WITHOUT_SCHEMA_STRICT",
        "WITH_SCHEMA", "WITH_SCHEMA_STRICT",
    )
    actual_ids: dict[str, dict[str, list[str]]] = {m: {} for m in mode_names}
    actual_counts: dict[str, Counter[str]] = {m: Counter() for m in mode_names}
    mode_errs: list[str] = []
    diag_errs: list[str] = []
    swap_errs: list[str] = []
    strict_errs: list[str] = []
    open_errs: list[str] = []
    open_unknown_seen: set[str] = set()
    diag_seen: set[str] = set()
    for e in entries:
        if not isinstance(e, dict):
            swap_errs.append("non-object entry")
            continue
        cid = str(e.get("case_id"))
        modes = e.get("modes")
        if not isinstance(modes, dict) or set(modes.keys()) != set(mode_names):
            mode_errs.append(f"{cid}: modes missing required four modes")
            modes = modes if isinstance(modes, dict) else {}
        for m in mode_names:
            cls = str(((modes.get(m) or {}).get("classification")))
            actual_counts[m][cls] += 1
            actual_ids[m].setdefault(cls, []).append(cid)
        actual_cls = {
            "WITHOUT_SCHEMA_DEFAULT": str((e.get("without_schema_actual") or {}).get("classification")),
            "WITHOUT_SCHEMA_STRICT": str((e.get("without_schema_strict_actual") or {}).get("classification")),
            "WITH_SCHEMA": str((e.get("with_schema_actual") or {}).get("classification")),
            "WITH_SCHEMA_STRICT": str((e.get("with_schema_strict_actual") or {}).get("classification")),
        }
        for m in mode_names:
            if str(((modes.get(m) or {}).get("classification"))) != actual_cls[m]:
                mode_errs.append(f"{cid}: modes.{m} classification disagrees with actual record")
        default_obj = e.get("without_schema_actual") or {}
        with_obj = e.get("with_schema_actual") or {}
        strict_wo = e.get("without_schema_strict_actual") or {}
        strict_w = e.get("with_schema_strict_actual") or {}
        field = expected_b03_field(cid)
        is_b03b = cid.startswith("B03B-")
        if is_b03b:
            # Stage-compiled B03B records.
            stages = default_obj.get("stages") or {}
            s2 = ((stages.get("stage2") or {}).get("compile")) if isinstance(stages, dict) else None
            if actual_cls["WITHOUT_SCHEMA_DEFAULT"] != "SCHEMA_REQUIRED_CORRECT":
                swap_errs.append(f"{cid}: B03B default classification {actual_cls['WITHOUT_SCHEMA_DEFAULT']}")
            else:
                errs = check_required_diag(
                    s2, code="schema_required_for_overwrite", target="sql.sqlite", field=field
                )
                if errs:
                    diag_errs.append(f"{cid} default stage2: {'; '.join(errs)}")
                diag_seen.add(cid)
            sws_compile = ((modes.get("WITHOUT_SCHEMA_STRICT") or {}).get("stage2_compile"))
            if actual_cls["WITHOUT_SCHEMA_STRICT"] == "SCHEMA_REQUIRED_CORRECT":
                errs = check_required_diag(
                    sws_compile, code="schema_required_for_overwrite",
                    target="sql.sqlite", field=field,
                )
                if errs:
                    diag_errs.append(f"{cid} strict-without stage2: {'; '.join(errs)}")
            else:
                strict_errs.append(
                    f"{cid}: B03B strict-without classification {actual_cls['WITHOUT_SCHEMA_STRICT']}"
                )
            ws_stages = with_obj.get("stages") or {}
            if not (
                with_obj.get("ok") is True
                and isinstance(ws_stages, dict)
                and (ws_stages.get("stage2") or {}).get("ok") is True
                and (ws_stages.get("stage3") or {}).get("ok") is True
            ):
                swap_errs.append(f"{cid}: B03B WITH_SCHEMA did not execute both stages correctly")
            wss = modes.get("WITH_SCHEMA_STRICT") or {}
            if not (
                wss.get("classification") == "EXECUTION_CORRECT"
                and wss.get("stage2_ok") is True
                and wss.get("stage3_ok") is True
                and ((wss.get("stage3") or {}).get("ok") is True)
            ):
                strict_errs.append(f"{cid}: B03B WITH_SCHEMA_STRICT did not execute both stages correctly")
            continue

        # Non-B03B single-pass records.
        orig = e.get("original_input") if isinstance(e.get("original_input"), dict) else {}
        if default_obj.get("schema_mode") != "WITHOUT_SCHEMA":
            swap_errs.append(f"{cid}: default schema_mode={default_obj.get('schema_mode')!r}")
        if with_obj.get("schema_mode") != "WITH_SCHEMA":
            swap_errs.append(f"{cid}: with-schema schema_mode={with_obj.get('schema_mode')!r}")
        if default_obj.get("strict_open_outputs") is not False:
            swap_errs.append(f"{cid}: default strict_open_outputs={default_obj.get('strict_open_outputs')!r}")
        if strict_wo.get("strict_open_outputs") is not True:
            swap_errs.append(f"{cid}: strict-without strict_open_outputs={strict_wo.get('strict_open_outputs')!r}")
        if with_obj.get("strict_open_outputs") is not False:
            swap_errs.append(f"{cid}: with-schema strict_open_outputs={with_obj.get('strict_open_outputs')!r}")
        if strict_w.get("strict_open_outputs") is not True:
            swap_errs.append(f"{cid}: with-strict strict_open_outputs={strict_w.get('strict_open_outputs')!r}")
        for key in ("source_a", "source_b", "method", "fixture"):
            if orig.get(key) != default_obj.get(key) or orig.get(key) != strict_wo.get(key):
                swap_errs.append(f"{cid}: {key} differs between original_input and actual record")
        dc = actual_cls["WITHOUT_SCHEMA_DEFAULT"]
        if dc == "SCHEMA_REQUIRED_CORRECT":
            errs = check_required_diag(
                default_obj.get("compile_a"),
                code="schema_required_for_overwrite", target="sql.sqlite", field=field,
            )
            if errs:
                diag_errs.append(f"{cid} default: {'; '.join(errs)}")
            diag_seen.add(cid)
        elif dc == "OPEN_UNKNOWN_DOCUMENTED":
            comp_a = default_obj.get("compile_a") or {}
            if comp_a.get("rc") != 0 or comp_a.get("diag") is not None or not str(comp_a.get("sql") or "").strip():
                open_errs.append(f"{cid}: OPEN_UNKNOWN_DOCUMENTED must come from successful real compile with SQL")
            ev = default_obj.get("open_evidence") or {}
            cks = ev.get("checks") or {}
            if not (
                cid in HISTORICAL_OPEN_UNKNOWN_IDS
                and ev.get("failure_kind") is None
                and isinstance(cks, dict)
                and bool(cks)
                and all(v is True for v in cks.values())
                and isinstance(default_obj.get("raw_columns"), list)
                and any(re.search(r":[0-9]+$", str(c)) for c in default_obj.get("raw_columns") or [])
            ):
                open_errs.append(f"{cid}: OPEN_UNKNOWN_DOCUMENTED lacks complete positive evidence")
            open_unknown_seen.add(cid)
        else:
            diag_errs.append(f"{cid}: unexpected default classification {dc}")
        sw = actual_cls["WITHOUT_SCHEMA_STRICT"]
        if sw == "UNPROVEN_OPEN_OUTPUT_CORRECT":
            errs = check_unproven_diag((modes.get("WITHOUT_SCHEMA_STRICT") or {}).get("compile"))
            if errs:
                diag_errs.append(f"{cid} strict-without: {'; '.join(errs)}")
        elif sw == "SCHEMA_REQUIRED_CORRECT":
            errs = check_required_diag(
                (modes.get("WITHOUT_SCHEMA_STRICT") or {}).get("compile"),
                code="schema_required_for_overwrite", target="sql.sqlite", field=field,
            )
            if errs:
                diag_errs.append(f"{cid} strict-without: {'; '.join(errs)}")
        else:
            diag_errs.append(f"{cid}: unexpected strict-without classification {sw}")
        # WITH_SCHEMA and WITH_SCHEMA_STRICT must both be real successful executions.
        if actual_cls["WITH_SCHEMA"] != "EXECUTION_CORRECT":
            swap_errs.append(f"{cid}: WITH_SCHEMA classification {actual_cls['WITH_SCHEMA']}")
        else:
            comp_a = with_obj.get("compile_a") or {}
            if not (
                comp_a.get("rc") == 0
                and comp_a.get("diag") is None
                and str(comp_a.get("sql") or "").strip()
                and with_obj.get("ok") is True
            ):
                swap_errs.append(f"{cid}: WITH_SCHEMA record is not a real successful execution")
        if actual_cls["WITH_SCHEMA_STRICT"] != "EXECUTION_CORRECT":
            strict_errs.append(f"{cid}: WITH_SCHEMA_STRICT classification {actual_cls['WITH_SCHEMA_STRICT']}")
        else:
            wss = modes.get("WITH_SCHEMA_STRICT") or {}
            comp_ws = wss.get("compile") or {}
            if not (
                comp_ws.get("rc") == 0
                and comp_ws.get("diag") is None
                and str(comp_ws.get("sql") or "").strip()
                and strict_w.get("ok") is True
            ):
                strict_errs.append(f"{cid}: WITH_SCHEMA_STRICT record is not a real successful execution")

    expected_counts = {
        "WITHOUT_SCHEMA_DEFAULT": {"SCHEMA_REQUIRED_CORRECT": 123, "OPEN_UNKNOWN_DOCUMENTED": 81},
        "WITHOUT_SCHEMA_STRICT": {"SCHEMA_REQUIRED_CORRECT": 123, "UNPROVEN_OPEN_OUTPUT_CORRECT": 81},
        "WITH_SCHEMA": {"EXECUTION_CORRECT": 204},
        "WITH_SCHEMA_STRICT": {"EXECUTION_CORRECT": 204},
    }
    counts_errs: list[str] = []
    for m in mode_names:
        if dict(actual_counts[m]) != expected_counts[m]:
            counts_errs.append(f"{m}: got {dict(actual_counts[m])} expected {expected_counts[m]}")
    # mode_classification_ids must be a complete, duplicate-free partition of 204 IDs.
    summary = (b03_doc.get("b03_ledger") or {}).get("summary") or {}
    stored_ids = summary.get("mode_classification_ids")
    ids_errs: list[str] = []
    if not isinstance(stored_ids, dict):
        ids_errs.append("summary.mode_classification_ids missing")
    else:
        for m in mode_names:
            mmodes = stored_ids.get(m)
            if not isinstance(mmodes, dict):
                ids_errs.append(f"mode_classification_ids.{m} missing")
                continue
            listed: list[str] = []
            for cls, id_list in mmodes.items():
                if not isinstance(id_list, list):
                    ids_errs.append(f"{m}.{cls} not a list")
                    continue
                listed.extend(str(x) for x in id_list)
            if len(listed) != len(set(listed)):
                ids_errs.append(f"{m}: duplicate ID in mode_classification_ids")
            if set(listed) != baseline_b03_ids:
                ids_errs.append(
                    f"{m}: ID union size={len(set(listed))} expected={len(baseline_b03_ids)}; "
                    f"missing={sorted(baseline_b03_ids - set(listed))[:5]}"
                )
            for cls, id_list in mmodes.items():
                actual_cls_ids = sorted(actual_ids[m].get(cls, []))
                if isinstance(id_list, list) and sorted(str(x) for x in id_list) != actual_cls_ids:
                    ids_errs.append(f"{m}.{cls}: stored IDs disagree with entry classifications")
    mode_errs.extend(ids_errs)
    checks.append(_mk(
        "B03-MODE-INTEGRITY", not mode_errs,
        "all four modes have complete unique 204-ID partitions consistent with entries"
        if not mode_errs else f"{len(mode_errs)} mode/ID error(s): {mode_errs[:6]}",
        {"errors": mode_errs[:40]},
    ))
    sum_errs: list[str] = []
    if summary.get("total") != len(entries) or len(entries) != 204:
        sum_errs.append(f"summary.total={summary.get('total')} entries={len(entries)}")
    stored_mc = summary.get("mode_classification_counts")
    recomputed_mc = {m: dict(actual_counts[m]) for m in mode_names}
    if stored_mc != recomputed_mc:
        sum_errs.append(f"mode_classification_counts stored={stored_mc} recomputed={recomputed_mc}")
    recomputed_single = {
        "with_schema_execution_correct": actual_counts["WITH_SCHEMA"].get("EXECUTION_CORRECT", 0),
        "with_schema_regression": 204 - actual_counts["WITH_SCHEMA"].get("EXECUTION_CORRECT", 0),
        "without_schema_schema_required_correct": actual_counts["WITHOUT_SCHEMA_DEFAULT"].get("SCHEMA_REQUIRED_CORRECT", 0),
        "without_schema_open_unknown_documented": actual_counts["WITHOUT_SCHEMA_DEFAULT"].get("OPEN_UNKNOWN_DOCUMENTED", 0),
        "without_schema_execution_correct": actual_counts["WITHOUT_SCHEMA_DEFAULT"].get("EXECUTION_CORRECT", 0),
        "without_schema_strict_unproven_open_output_correct": actual_counts["WITHOUT_SCHEMA_STRICT"].get("UNPROVEN_OPEN_OUTPUT_CORRECT", 0),
        "without_schema_strict_schema_required_correct": actual_counts["WITHOUT_SCHEMA_STRICT"].get("SCHEMA_REQUIRED_CORRECT", 0),
        "without_schema_strict_execution_correct": actual_counts["WITHOUT_SCHEMA_STRICT"].get("EXECUTION_CORRECT", 0),
        "with_schema_strict_execution_correct": actual_counts["WITH_SCHEMA_STRICT"].get("EXECUTION_CORRECT", 0),
    }
    for k, v in recomputed_single.items():
        if summary.get(k) != v:
            sum_errs.append(f"summary.{k}={summary.get(k)!r} recomputed={v}")
    checks.append(_mk(
        "B03-SUMMARY-RECOMPUTED", not sum_errs,
        "B03 summary counts recomputed from ledger entries match stored summary"
        if not sum_errs else "; ".join(sum_errs[:8]),
        {"errors": sum_errs[:30]},
    ))
    checks.append(_mk(
        "B03-MODE-COUNTS-CONTRACT", not counts_errs,
        "default=123 schema_required + 81 OPEN; strict=123 schema_required + 81 UNPROVEN; with-schema=204 EXECUTION_CORRECT (both modes)"
        if not counts_errs else "; ".join(counts_errs),
        {"actual_counts": {m: dict(actual_counts[m]) for m in mode_names}},
    ))
    checks.append(_mk(
        "B03-DIAGNOSTICS-FIELD-TARGET", not diag_errs,
        f"all {len(diag_seen)} diagnostic entries carry expected code/target/field and no executable SQL"
        if not diag_errs else f"{len(diag_errs)} error(s): {diag_errs[:6]}",
        {"errors": diag_errs[:40]},
    ))
    checks.append(_mk(
        "B03-WITH-WITHOUT-NOT-SWAPPED", not swap_errs,
        "WITH_SCHEMA / WITHOUT_SCHEMA / strict mode records are provenance-consistent and not swapped"
        if not swap_errs else f"{len(swap_errs)} error(s): {swap_errs[:6]}",
        {"errors": swap_errs[:30]},
    ))
    checks.append(_mk(
        "B03-STRICT-NO-SILENT-WRONG", not strict_errs,
        "strict mode without schema never silently executes wrong results; WITH_SCHEMA_STRICT executes all 204 correctly"
        if not strict_errs else f"{len(strict_errs)} error(s): {strict_errs[:6]}",
        {"errors": strict_errs[:30]},
    ))
    if not open_errs:
        open_errs.append(
            f"positive evidence count={len(open_unknown_seen)} ids={len(open_unknown_seen & HISTORICAL_OPEN_UNKNOWN_IDS)}"
            if len(open_unknown_seen) != len(HISTORICAL_OPEN_UNKNOWN_IDS)
            else ""
        )
        open_errs = [e for e in open_errs if e]
    checks.append(_mk(
        "B03-OPEN-EVIDENCE-POSITIVE", not open_errs,
        "81 OPEN_UNKNOWN_DOCUMENTED entries are all inside frozen historical set with complete positive evidence"
        if not open_errs else f"{len(open_errs)} error(s): {open_errs[:6]}",
        {"errors": open_errs[:30]},
    ))
    return checks


def validate_b1a_document(
    b1a_doc: Any,
    cli_sha: str | None,
    baseline_b03_ids: set[str],
    baseline_b04_ids: set[str],
    b03_doc: Any,
) -> list[dict[str, Any]]:
    checks: list[dict[str, Any]] = []
    if not isinstance(b1a_doc, dict):
        checks.append(_mk("B1A-REPORT-EXISTS", False, "missing/invalid B1A report"))
        return checks
    checks.append(_mk("B1A-REPORT-EXISTS", True, "B1A report exists"))
    fmt_required = (
        "mode", "cli_sha256", "case_count", "status_counts", "baseline_diff",
        "statistics", "results", "evaluation",
    )
    fmt_errs = [f"missing {k}" for k in fmt_required if k not in b1a_doc]
    fmt_errs += [k for k in ("matrix_summary", "mid_summary", "obligations_summary") if k not in b1a_doc]
    checks.append(_mk(
        "B1A-REPORT-FORMAT", not fmt_errs,
        "B1A report has required fields" if not fmt_errs else "; ".join(fmt_errs),
        {"errors": fmt_errs},
    ))
    sha_errs = check_cli_sha_alignment({"B1A.cli_sha256": b1a_doc.get("cli_sha256")}, cli_sha)
    checks.append(_mk(
        "B1A-CLI-SHA-MATCH", not sha_errs,
        f"report cli_sha256={b1a_doc.get('cli_sha256')} current={cli_sha}" if not sha_errs else "; ".join(sha_errs),
        {"errors": sha_errs},
    ))
    b1a_ok = (
        isinstance(b1a_doc.get("cli_sha256"), str)
        and b1a_doc.get("cli_sha256") == cli_sha
    )
    results = b1a_doc.get("results") if isinstance(b1a_doc.get("results"), list) else []
    result_ids = [str(r.get("case_id")) for r in results if isinstance(r, dict)]
    result_map = {str(r.get("case_id")): r for r in results if isinstance(r, dict)}
    duplicates = sorted(k for k, v in Counter(result_ids).items() if v > 1)
    inventory_ids = _stable_inventory_ids()
    integrity_errs: list[str] = []
    if len(results) != 801:
        integrity_errs.append(f"results length={len(results)} != 801")
    if b1a_doc.get("case_count") != 801:
        integrity_errs.append(f"case_count={b1a_doc.get('case_count')} != 801")
    if duplicates:
        integrity_errs.append(f"duplicate result case_id(s): {duplicates[:10]}")
    if set(result_ids) != inventory_ids:
        integrity_errs.append(
            f"result ID set != frozen 801 inventory: missing={sorted(inventory_ids - set(result_ids))[:5]} "
            f"extra={sorted(set(result_ids) - inventory_ids)[:5]}"
        )
    for idx, r in enumerate(results):
        if not isinstance(r, dict) or not all(k in r for k in ("case_id", "status", "detail", "expected", "observed")):
            integrity_errs.append(f"result[{idx}] missing required result fields")
            if len(integrity_errs) > 12:
                break
    classifications = ((b1a_doc.get("baseline_diff") or {}).get("classifications") or {})
    if not isinstance(classifications, dict):
        integrity_errs.append("baseline_diff.classifications not an object")
        classifications = {}
    if set(classifications.keys()) != set(result_ids):
        integrity_errs.append(
            "classification keys do not equal result IDs: "
            f"missing={sorted(set(result_ids) - set(classifications))[:5]} "
            f"extra={sorted(set(classifications) - set(result_ids))[:5]}"
        )
    checks.append(_mk(
        "B1A-RESULTS-INTEGRITY", not integrity_errs,
        "801 unique results match frozen inventory and classification keys one-to-one"
        if not integrity_errs else f"{len(integrity_errs)} error(s): {integrity_errs[:6]}",
        {"errors": integrity_errs[:30]},
    ))
    # Recompute summaries from actual result records.
    status_counts = Counter(str(r.get("status")) for r in results if isinstance(r, dict))
    recompute_errs: list[str] = []
    if dict(status_counts) != b1a_doc.get("status_counts"):
        recompute_errs.append(
            f"status_counts stored={b1a_doc.get('status_counts')} recomputed={dict(status_counts)}"
        )
    stats = b1a_doc.get("statistics") or {}
    cur = stats.get("current_results") if isinstance(stats, dict) else None
    if not isinstance(cur, dict):
        recompute_errs.append("statistics.current_results missing")
    else:
        if cur.get("total") != len(results):
            recompute_errs.append(f"statistics.current_results.total={cur.get('total')} != {len(results)}")
        if cur.get("by_status") != dict(status_counts):
            recompute_errs.append("statistics.current_results.by_status != recomputed status counts")
        if cur.get("real_by_status") != dict(status_counts):
            recompute_errs.append("statistics.current_results.real_by_status != recomputed status counts")
        if cur.get("real_total") != len(results):
            recompute_errs.append(f"statistics.current_results.real_total={cur.get('real_total')} != {len(results)}")
        if cur.get("simulated_count") != 0:
            recompute_errs.append("simulated_count must be 0")
    checks.append(_mk(
        "B1A-STATUS-SUMMARY-RECOMPUTED", not recompute_errs,
        "B1A status_counts and statistics.current_results recomputed from 801 result details"
        if not recompute_errs else "; ".join(recompute_errs[:8]),
        {"recomputed_status_counts": dict(status_counts), "errors": recompute_errs[:20]},
    ))
    cls_counts = Counter(str(v) for v in classifications.values())
    expected_counts = {
        "EXPECTED_MATCH": 552, "CHANGED_FAILURE": 137, "NEW_FAILURE": 18,
        "KNOWN_FAILURE": 81, "UNRESOLVED": 13,
    }
    checks.append(_mk(
        "B1A-CLASSIFICATION-COUNTS", dict(cls_counts) == expected_counts,
        f"got={dict(cls_counts)} expected={expected_counts}",
        {"recomputed": dict(cls_counts)},
    ))
    entries = ((b03_doc or {}).get("b03_ledger") or {}).get("entries") if isinstance(b03_doc, dict) else None
    entries = entries if isinstance(entries, list) else []
    b03_entries = {str(e.get("case_id")): e for e in entries if isinstance(e, dict)}
    diag_b03 = {
        cid for cid, e in b03_entries.items()
        if ((e.get("without_schema_actual") or {}).get("classification")) == "SCHEMA_REQUIRED_CORRECT"
    }
    doc_b03 = {
        cid for cid, e in b03_entries.items()
        if ((e.get("without_schema_actual") or {}).get("classification")) == "OPEN_UNKNOWN_DOCUMENTED"
    }
    b03_split_ok = (
        len(entries) == 204
        and len(b03_entries) == 204
        and len(diag_b03) == 123
        and len(doc_b03) == 81
        and (diag_b03 | doc_b03) == baseline_b03_ids
        and doc_b03 == set(HISTORICAL_OPEN_UNKNOWN_IDS)
    )
    checks.append(_mk(
        "B03-LEDGER-SPLIT", b03_split_ok,
        f"B03 ledger 204 unique = {len(diag_b03)} schema_required_for_overwrite + {len(doc_b03)} OPEN_UNKNOWN_DOCUMENTED; equals frozen baseline set",
        {"entries": len(entries), "unique": len(b03_entries), "diag": len(diag_b03), "doc": len(doc_b03)},
    ))
    changed = {cid for cid, v in classifications.items() if v == "CHANGED_FAILURE"}
    new = {cid for cid, v in classifications.items() if v == "NEW_FAILURE"}
    drift = changed | new
    dialect_a = {f"DIALECT-{t}-A" for t in DIALECT_TARGETS}
    dialect_sqlite_b = "DIALECT-sql.sqlite-B"
    expected_changed = diag_b03 | baseline_b04_ids
    expected_new = B03_NEW_IDS | dialect_a | {dialect_sqlite_b}
    expected_drift = expected_changed | expected_new
    checks.append(_mk(
        "B1A-TOTAL-801",
        b1a_doc.get("case_count") == 801 and len(results) == 801,
        f"case_count={b1a_doc.get('case_count')} results={len(results)}",
    ))
    checks.append(_mk(
        "B1A-CHANGED-SET-EXACT", changed == expected_changed,
        f"CHANGED_FAILURE count={len(changed)} expected={len(expected_changed)}; "
        f"unexpected={sorted(changed - expected_changed)} missing={sorted(expected_changed - changed)}",
        {"unexpected": sorted(changed - expected_changed), "missing": sorted(expected_changed - changed)},
    ))
    checks.append(_mk(
        "B1A-NEW-SET-EXACT", new == expected_new,
        f"NEW_FAILURE count={len(new)} expected={len(expected_new)}; "
        f"unexpected={sorted(new - expected_new)} missing={sorted(expected_new - new)}",
        {"ids": sorted(new)},
    ))
    checks.append(_mk(
        "B1A-DRIFT-TOTAL-155",
        drift == expected_drift and len(drift) == 155,
        f"authorized drift total={len(drift)} expected=155 "
        f"(123 B03 diagnostics + 14 B04 case-collision diagnostics + 4 B03 new empty-filter diagnostics + 13 dialect-A + sqlite-B)",
    ))
    # Full diagnostic detail validation for every drift item: code + target + field.
    diag_errs: list[str] = []
    drift_only = diag_b03 | B03_NEW_IDS
    for cid in sorted(diag_b03 | B03_NEW_IDS):
        r = result_map.get(cid)
        if r is None:
            diag_errs.append(f"{cid}: result record missing")
            continue
        if r.get("status") != "COMPILE_REJECTED":
            diag_errs.append(f"{cid}: status={r.get('status')!r}")
        if cid == "LINEAGE-AGREE-T01":
            obs = r.get("observed")
            if not (
                isinstance(obs, dict)
                and obs.get("inline") == 60
                and obs.get("materialized_view") == "COMPILE_REJECTED"
                and str(r.get("expected")) == "60"
            ):
                diag_errs.append(f"{cid}: lineage agreement evidence unexpected: expected={r.get('expected')!r} observed={obs!r}")
        elif r.get("expected") is not None or r.get("observed") is not None:
            diag_errs.append(f"{cid}: diagnostic path unexpectedly carries expected/observed results")
        notes = r.get("notes") or {}
        if any(str(notes.get(k) or "").strip() for k in ("sql_a", "sql_b", "sql")):
            diag_errs.append(f"{cid}: diagnostic path notes carry executable SQL")
        detail = str(r.get("detail") or "")
        field = expected_b03_field(cid)
        if "error[schema_required_for_overwrite]" not in detail:
            diag_errs.append(f"{cid}: detail lacks error[schema_required_for_overwrite]")
        if f"field '{field}'" not in detail:
            diag_errs.append(f"{cid}: detail does not name field {field!r}")
        if "target sql.sqlite" not in detail:
            diag_errs.append(f"{cid}: detail does not name target sql.sqlite")
        if "cannot safely overwrite" not in detail:
            diag_errs.append(f"{cid}: detail lacks overwrite wording")
        if "wrong_field" in detail:
            diag_errs.append(f"{cid}: detail contains wrong_field")
    for cid in sorted(baseline_b04_ids | {dialect_sqlite_b}):
        r = result_map.get(cid)
        if r is None:
            diag_errs.append(f"{cid}: result record missing")
            continue
        if r.get("status") != "COMPILE_REJECTED":
            diag_errs.append(f"{cid}: status={r.get('status')!r}")
        if r.get("expected") is not None or r.get("observed") is not None:
            diag_errs.append(f"{cid}: diagnostic path unexpectedly carries expected/observed results")
        detail = str(r.get("detail") or "")
        if "error[target_identifier_collision]" not in detail:
            diag_errs.append(f"{cid}: detail lacks error[target_identifier_collision]")
        pair = ("amount", "AMOUNT") if cid.startswith("B04-03-") else (
            ("X", "x") if cid.startswith("B04-02-") else ("x", "X")
        )
        for name in pair:
            if f"'{name}'" not in detail:
                diag_errs.append(f"{cid}: detail does not name conflicting alias {name!r}")
        if "target sql.sqlite" not in detail:
            diag_errs.append(f"{cid}: detail does not name target sql.sqlite")
        # B04 details include the alias hint; the frozen dialect probe detail is
        # truncated before the hint by the Batch 1A verifier, so only require
        # the hint where the verifier preserves it.
        if cid.startswith("B04-") and "rename" not in detail.lower():
            diag_errs.append(f"{cid}: detail lacks rename hint")
    for target in DIALECT_TARGETS:
        cid = f"DIALECT-{target}-A"
        r = result_map.get(cid)
        if r is None:
            diag_errs.append(f"{cid}: result record missing")
            continue
        if r.get("status") != "COMPILE_REJECTED":
            diag_errs.append(f"{cid}: status={r.get('status')!r}")
        if r.get("expected") is not None or r.get("observed") is not None:
            diag_errs.append(f"{cid}: diagnostic path unexpectedly carries expected/observed results")
        detail = str(r.get("detail") or "")
        if "error[schema_required_for_overwrite]" not in detail:
            diag_errs.append(f"{cid}: detail lacks error[schema_required_for_overwrite]")
        if "field 'amount'" not in detail:
            diag_errs.append(f"{cid}: detail does not name field 'amount'")
        if f"target {target}" not in detail:
            diag_errs.append(f"{cid}: detail does not name target {target}")
        if (r.get("notes") or {}).get("target") != target:
            diag_errs.append(f"{cid}: notes.target != {target}")
    # Ledger diagnostics must agree with B1A detail field/target for all 123 diagnostic cases.
    for cid in sorted(diag_b03):
        e = b03_entries.get(cid) or {}
        field = expected_b03_field(cid)
        if cid.startswith("B03B-"):
            stages = ((e.get("without_schema_actual") or {}).get("stages") or {})
            comp = ((stages.get("stage2") or {}).get("compile")) if isinstance(stages, dict) else None
        else:
            comp = (e.get("without_schema_actual") or {}).get("compile_a")
        errs = check_required_diag(comp, code="schema_required_for_overwrite", target="sql.sqlite", field=field)
        if errs:
            diag_errs.append(f"{cid}: B03 ledger diagnostic disagrees: {'; '.join(errs)}")
    checks.append(_mk(
        "B1A-DRIFT-REAL-DIAGNOSTICS", not diag_errs,
        f"all 155 drift items are real structured diagnostics with exact code/target/field and no SQL"
        if not diag_errs else f"{len(diag_errs)} error(s): {diag_errs[:6]}",
        {
            "checked_drift": len(expected_drift),
            "b03_diag_cases": len(drift_only),
            "b04_collision_cases": len(baseline_b04_ids),
            "dialect_a_cases": len(dialect_a),
            "mismatches": diag_errs[:40],
        },
    ))
    checks.append(_mk(
        "B03-REMAINING-81-DOCUMENTED",
        all(classifications.get(cid) == "KNOWN_FAILURE" for cid in doc_b03)
        and all(cid in baseline_b03_ids for cid in doc_b03)
        and doc_b03 == set(HISTORICAL_OPEN_UNKNOWN_IDS)
        and len(doc_b03) == 81,
        "81 B03 cases without static field evidence stay KNOWN_FAILURE (open unknown-field boundary), never counted as fixed",
        {"count": len(doc_b03), "ids_equal_frozen_81": doc_b03 == set(HISTORICAL_OPEN_UNKNOWN_IDS)},
    ))
    hist15 = baseline_b04_ids | {dialect_sqlite_b}
    checks.append(_mk(
        "B1C-HISTORICAL-15-SUBSET",
        hist15 <= drift and all(classifications.get(cid) in ("CHANGED_FAILURE", "NEW_FAILURE") for cid in hist15),
        f"Batch 1C historical 15 transitions all remain authorized drift items ({len(hist15)}/15)",
    ))
    drift_errors = ((b1a_doc.get("baseline_diff") or {}).get("drift_errors") or [])
    drift_err_text = " | ".join(str(x) for x in drift_errors)
    drift_errs_missing = [cid for cid in sorted(drift) if cid not in drift_err_text]
    checks.append(_mk(
        "B1A-DRIFT-ERRORS-CONSISTENT",
        isinstance(drift_errors, list) and len(drift_errors) == len(drift) == 155 and not drift_errs_missing,
        f"drift_errors count={len(drift_errors) if isinstance(drift_errors, list) else 'n/a'} expected=155",
        {"missing_ids_in_drift_errors": drift_errs_missing[:10]},
    ))
    return checks


def validate_b1b_document(
    b1b_doc: Any,
    cli_sha: str | None,
    baseline_b03_ids: set[str],
) -> list[dict[str, Any]]:
    checks: list[dict[str, Any]] = []
    if not isinstance(b1b_doc, dict):
        checks.append(_mk("B1B-REPORT-EXISTS", False, "missing/invalid B1B report"))
        return checks
    checks.append(_mk("B1B-REPORT-EXISTS", True, "B1B report exists"))
    nested_shas = {
        "B1B.cli_sha256": b1b_doc.get("cli_sha256"),
        "B1B.round5a_r2.cli_sha256": (b1b_doc.get("round5a_r2") or {}).get("cli_sha256"),
        "B1B.round5b.cli_sha256": (b1b_doc.get("round5b") or {}).get("cli_sha256"),
        "B1B.batch1b_closure.cli_sha256": (b1b_doc.get("batch1b_closure") or {}).get("cli_sha256"),
    }
    sha_errs = check_cli_sha_alignment(nested_shas, cli_sha)
    checks.append(_mk(
        "B1B-CLI-SHA-MATCH", not sha_errs,
        f"report cli_sha256={b1b_doc.get('cli_sha256')} current={cli_sha}" if not sha_errs else "; ".join(sha_errs),
        {"errors": sha_errs, "nested": nested_shas},
    ))
    fmt_required = (
        "suite", "mode", "cli_sha256", "matrix", "mid", "b03_clearing",
        "extra_root_cause", "round2_permanent_regressions", "round3_permanent_regressions",
        "round4_permanent_regressions", "round5a_permanent_regressions", "round5a_r2",
        "round5a_r3_permanent_regressions", "round5b", "batch1b_closure", "overall",
    )
    fmt_errs = [f"missing {k}" for k in fmt_required if k not in b1b_doc]
    checks.append(_mk(
        "B1B-REPORT-FORMAT", not fmt_errs,
        "B1B report has required suite fields" if not fmt_errs else "; ".join(fmt_errs),
        {"errors": fmt_errs},
    ))
    overall = b1b_doc.get("overall") or {}
    expected_true = (
        "matrix_ok", "mid_ok", "clearing_ok", "round3_ok", "round4_ok",
        "round5a_ok", "round5a_r2_ok", "round5a_r3_ok", "round5b_ok",
        "batch1b_closure_ok", "adapter_ok",
    )
    flags_ok = all(overall.get(k) is True for k in expected_true)
    checks.append(_mk(
        "B1B-OVERALL-FLAGS", flags_ok,
        f"all required Batch 1B flags true; extra_ok={overall.get('extra_ok')} round2_ok={overall.get('round2_ok')} all_ok={overall.get('all_ok')} exit_code={overall.get('exit_code')}",
    ))
    integ_errs: list[str] = []
    matrix = b1b_doc.get("matrix") or {}
    matrix_results = matrix.get("results") if isinstance(matrix.get("results"), list) else []
    if matrix.get("count") != 640 or len(matrix_results) != 640:
        integ_errs.append(f"matrix count={matrix.get('count')} results={len(matrix_results)} != 640")
    m_ids = [str(r.get("case_id")) for r in matrix_results if isinstance(r, dict)]
    if len(set(m_ids)) != len(m_ids) or len(m_ids) != 640:
        integ_errs.append("matrix result IDs missing/duplicated")
    m_counts = Counter(str(r.get("status")) for r in matrix_results if isinstance(r, dict))
    if matrix.get("status_counts") != dict(m_counts) or dict(m_counts) != {"MATCH": 640}:
        integ_errs.append(f"matrix status_counts stored={matrix.get('status_counts')} recomputed={dict(m_counts)}")
    if matrix.get("failures") != []:
        integ_errs.append(f"matrix failures={len(matrix.get('failures') or [])} != 0")
    mid = b1b_doc.get("mid") or {}
    mid_results = mid.get("results") if isinstance(mid.get("results"), list) else []
    if mid.get("count") != 64 or len(mid_results) != 64:
        integ_errs.append(f"mid count={mid.get('count')} results={len(mid_results)} != 64")
    mi_ids = [str(r.get("case_id")) for r in mid_results if isinstance(r, dict)]
    if len(set(mi_ids)) != len(mi_ids) or len(mi_ids) != 64:
        integ_errs.append("mid result IDs missing/duplicated")
    mi_counts = Counter(str(r.get("status")) for r in mid_results if isinstance(r, dict))
    if mid.get("status_counts") != dict(mi_counts) or dict(mi_counts) != {"MATCH": 64}:
        integ_errs.append(f"mid status_counts stored={mid.get('status_counts')} recomputed={dict(mi_counts)}")
    if mid.get("failures") != []:
        integ_errs.append(f"mid failures={len(mid.get('failures') or [])} != 0")
    clearing = b1b_doc.get("b03_clearing") or {}
    clear_summary = clearing.get("summary") or {}
    clear_items = clearing.get("items") if isinstance(clearing.get("items"), list) else []
    c_ids = [str(it.get("case_id")) for it in clear_items if isinstance(it, dict)]
    if len(clear_items) != 204 or len(set(c_ids)) != 204 or set(c_ids) != baseline_b03_ids:
        integ_errs.append(f"b03_clearing items len={len(clear_items)} unique={len(set(c_ids))} != baseline 204")
    c_classes = Counter(str(it.get("classification")) for it in clear_items if isinstance(it, dict))
    if clear_summary.get("total") != len(clear_items):
        integ_errs.append(f"clearing summary total={clear_summary.get('total')} != {len(clear_items)}")
    if clear_summary.get("by_classification") != dict(c_classes):
        integ_errs.append(f"clearing by_classification stored={clear_summary.get('by_classification')} recomputed={dict(c_classes)}")
    if dict(c_classes) != {"FIXED_WITH_SCHEMA": 204}:
        integ_errs.append(f"clearing classes={dict(c_classes)} != FIXED_WITH_SCHEMA:204")
    # All per-round result lists: complete IDs, unique, passed recomputed.
    def _round_check(label: str, section: Any, expected_total: int, expected_passed: int | None = None) -> None:
        if not isinstance(section, dict):
            integ_errs.append(f"{label}: missing section")
            return
        results = section.get("results")
        if not isinstance(results, list) or len(results) != expected_total:
            integ_errs.append(f"{label}: results length={len(results) if isinstance(results, list) else 'n/a'} != {expected_total}")
            return
        ids = [str(r.get("case_id")) for r in results if isinstance(r, dict)]
        if len(ids) != len(set(ids)):
            integ_errs.append(f"{label}: duplicate result IDs")
        passed = sum(1 for r in results if isinstance(r, dict) and r.get("passed") is True)
        if section.get("total") is not None and section.get("total") != len(results):
            integ_errs.append(f"{label}: total={section.get('total')} != {len(results)}")
        if section.get("passed") is not None and section.get("passed") != passed:
            integ_errs.append(f"{label}: passed={section.get('passed')} recomputed={passed}")
        if expected_passed is not None and passed != expected_passed:
            integ_errs.append(f"{label}: recomputed passed={passed} expected={expected_passed}")
        failures = section.get("failures")
        if isinstance(failures, list):
            fail_ids = {str(f.get("case_id")) for f in failures if isinstance(f, dict)}
            actual_fail_ids = {str(r.get("case_id")) for r in results if isinstance(r, dict) and r.get("passed") is not True}
            if fail_ids != actual_fail_ids:
                integ_errs.append(f"{label}: failures list {sorted(fail_ids)} != actual failing {sorted(actual_fail_ids)}")

    _round_check("extra_root_cause", b1b_doc.get("extra_root_cause"), 131, 129)
    _round_check("round2_permanent_regressions", b1b_doc.get("round2_permanent_regressions"), 376, 375)
    _round_check("round3_permanent_regressions", b1b_doc.get("round3_permanent_regressions"), 1023, 1023)
    _round_check("round4_permanent_regressions", b1b_doc.get("round4_permanent_regressions"), 551, 551)
    _round_check("round5a_permanent_regressions", b1b_doc.get("round5a_permanent_regressions"), 519, 519)
    r5a2 = b1b_doc.get("round5a_r2") or {}
    if r5a2.get("main_attempted") != 942 or r5a2.get("main_passed") != 942 or r5a2.get("main_failed") != 0:
        integ_errs.append(
            f"round5a_r2 main counts={r5a2.get('main_attempted')}/{r5a2.get('main_passed')}/{r5a2.get('main_failed')}"
        )
    if r5a2.get("ok") is not True or r5a2.get("integrity_ok") is not True or r5a2.get("counts_ok") is not True:
        integ_errs.append("round5a_r2 ok/integrity/counts not true")
    r5a3 = b1b_doc.get("round5a_r3_permanent_regressions") or {}
    if r5a3.get("total") != 93 or r5a3.get("passed") != 93 or r5a3.get("failed") != 0:
        integ_errs.append(f"round5a_r3 counts={r5a3.get('total')}/{r5a3.get('passed')}/{r5a3.get('failed')}")
    r5b = b1b_doc.get("round5b") or {}
    r5b_res = r5b.get("results") if isinstance(r5b.get("results"), list) else []
    if len(r5b_res) != 135:
        integ_errs.append(f"round5b results length={len(r5b_res)} != 135")
    r5b_ids = [str(r.get("case_id")) for r in r5b_res if isinstance(r, dict)]
    if len(r5b_ids) != len(set(r5b_ids)):
        integ_errs.append("round5b duplicate result IDs")
    r5b_passed = sum(1 for r in r5b_res if isinstance(r, dict) and r.get("passed") is True)
    if r5b.get("passed") != r5b_passed or r5b.get("attempted") != len(r5b_res) or r5b.get("failed") != 0:
        integ_errs.append(f"round5b counts attempted={r5b.get('attempted')} passed={r5b.get('passed')} recomputed={r5b_passed}")
    nested_closure = b1b_doc.get("batch1b_closure") or {}
    if not (
        nested_closure.get("cli_sha256") == cli_sha
        and nested_closure.get("ok") is True
        and nested_closure.get("all_ok") is True
        and nested_closure.get("counts_ok") is True
        and nested_closure.get("exit_code") == 0
    ):
        integ_errs.append("batch1b_closure nested summary not fully passing")
    checks.append(_mk(
        "B1B-RESULTS-INTEGRITY", not integ_errs,
        "B1B matrix/mid/clearing/round results complete, unique, and summaries recomputed from details"
        if not integ_errs else f"{len(integ_errs)} error(s): {integ_errs[:6]}",
        {"errors": integ_errs[:40]},
    ))
    checks.append(_mk(
        "B1B-MATRIX-MID-CLEARING",
        matrix.get("count") == 640 and matrix.get("failures") == []
        and matrix.get("status_counts") == {"MATCH": 640}
        and mid.get("count") == 64 and mid.get("failures") == []
        and clear_summary.get("total") == 204
        and clear_summary.get("by_classification") == {"FIXED_WITH_SCHEMA": 204},
        f"matrix={matrix.get('count')} {matrix.get('status_counts')} failures={len(matrix.get('failures', []))}; "
        f"mid={mid.get('count')} failures={len(mid.get('failures', []))}; "
        f"clearing={clear_summary.get('total')} {clear_summary.get('by_classification')}",
    ))
    extra = b1b_doc.get("extra_root_cause") or {}
    extra_fail_ids = {str(f.get("case_id")) for f in extra.get("failures", [])}
    r2 = b1b_doc.get("round2_permanent_regressions") or {}
    r2_fail_ids = {str(f.get("case_id")) for f in r2.get("failures", [])}
    checks.append(_mk(
        "B1B-ONLY-3-AUTHORIZED-REPLACED-EXPECTATIONS",
        extra.get("count") == 131 and extra.get("passed") == 129
        and extra_fail_ids == {"DIAG-EMPTY-CATALOG-VALID", "DIAG-EMPTY-CATALOG-EQUIVALENT"}
        and r2.get("total") == 376 and r2.get("passed") == 375
        and r2_fail_ids == {"J-R06-EMPTY-CATALOG"}
        and (extra_fail_ids | r2_fail_ids) == EMPTY_CATALOG_REPLACED_IDS,
        f"extra failures={sorted(extra_fail_ids)}; round2 failures={sorted(r2_fail_ids)}; all three are open-derive expectations replaced by schema_required_for_overwrite",
    ))
    r3 = b1b_doc.get("round3_permanent_regressions") or {}
    r4 = b1b_doc.get("round4_permanent_regressions") or {}
    r5a = b1b_doc.get("round5a_permanent_regressions") or {}
    r5a3_ok = r5a3.get("total") == 93 and r5a3.get("passed") == 93 and r5a3.get("failed") == 0
    checks.append(_mk(
        "B1B-ROUNDS-AND-CLOSURE",
        r3.get("total") == 1023 and r3.get("passed") == 1023 and r3.get("failed") == 0
        and r4.get("total") == 551 and r4.get("passed") == 551 and r4.get("failed") == 0
        and r5a.get("total") == 519 and r5a.get("passed") == 519 and r5a.get("failed") == 0
        and r5a2.get("ok") is True and r5a2.get("main_passed") == 942 and r5a2.get("main_failed") == 0
        and r5a3_ok
        and (r5b.get("round1_99_summary") or {}).get("passed") == 99
        and (r5b.get("round1_99_summary") or {}).get("failed") == 0
        and (r5b.get("r2_added_summary") or {}).get("passed") == 36
        and (r5b.get("r2_added_summary") or {}).get("failed") == 0
        and nested_closure.get("counts_ok") is True,
        "round3=1023/1023 round4=551/551 round5a=519/519 r5a-r2=942/942 r5a-r3=93/93 r5b=99/99+36/36 closure counts_ok",
    ))
    return checks


def validate_closure_document(closure_doc: Any, cli_sha: str | None) -> list[dict[str, Any]]:
    checks: list[dict[str, Any]] = []
    if not isinstance(closure_doc, dict):
        checks.append(_mk("B1B-CLOSURE-REPORT-EXISTS", False, "missing/invalid closure report"))
        return checks
    checks.append(_mk("B1B-CLOSURE-REPORT-EXISTS", True, "closure report exists"))
    secs = closure_doc.get("sections") or {}
    sec_ok = isinstance(secs, dict) and len(secs) == 5 and all(
        isinstance(v, dict) and v.get("failed") == 0 and v.get("passed") == v.get("total")
        for v in secs.values()
    )
    result_sets = (
        "fixed_results", "metamorphic_results", "fault_injection_results",
        "nb01_historical_results", "nb02_report_path_results",
    )
    list_errs: list[str] = []
    for key in result_sets:
        vals = closure_doc.get(key)
        if not isinstance(vals, list) or not vals:
            list_errs.append(f"{key} missing/empty")
            continue
        ids = [str(v.get("case_id")) for v in vals if isinstance(v, dict)]
        if len(ids) != len(set(ids)):
            list_errs.append(f"{key} duplicate case_id")
        if any(not isinstance(v, dict) or v.get("passed") is not True for v in vals):
            list_errs.append(f"{key} has non-passing result")
    if list_errs:
        checks.append(_mk("B1B-CLOSURE-RESULTS-INTEGRITY", False, "; ".join(list_errs)))
    else:
        checks.append(_mk(
            "B1B-CLOSURE-RESULTS-INTEGRITY", True,
            "closure result lists are non-empty, unique and all passing",
        ))
    sha_errs = check_cli_sha_alignment({"closure.cli_sha256": closure_doc.get("cli_sha256")}, cli_sha)
    checks.append(_mk(
        "B1B-CLOSURE-ONLY-PASS",
        closure_doc.get("ok") is True
        and closure_doc.get("all_ok") is True
        and closure_doc.get("counts_ok") is True
        and closure_doc.get("exit_code") == 0
        and sec_ok
        and not sha_errs,
        f"closure ok={closure_doc.get('ok')} all_ok={closure_doc.get('all_ok')} counts_ok={closure_doc.get('counts_ok')} exit={closure_doc.get('exit_code')}",
        {"sha_errors": sha_errs, "sections": {k: {"passed": v.get("passed"), "total": v.get("total")} for k, v in secs.items()} if isinstance(secs, dict) else None},
    ))
    return checks


def _case_ids(cases: Any) -> tuple[list[str], list[str]]:
    errs: list[str] = []
    ids: list[str] = []
    if not isinstance(cases, list):
        return [], ["cases list missing"]
    for idx, c in enumerate(cases):
        if not isinstance(c, dict):
            errs.append(f"case[{idx}] not object")
            continue
        cid = c.get("id") or c.get("case_id")
        if not isinstance(cid, str) or not cid:
            errs.append(f"case[{idx}] missing id")
            continue
        ids.append(cid)
    dup = sorted(k for k, v in Counter(ids).items() if v > 1)
    if dup:
        errs.append(f"duplicate ids: {dup[:10]}")
    return ids, errs


def validate_b1c_documents(
    b1c_doc: Any,
    r2_doc: Any,
    cli_sha: str | None,
    baseline_b04_ids: set[str],
) -> list[dict[str, Any]]:
    checks: list[dict[str, Any]] = []
    if not isinstance(b1c_doc, dict):
        checks.append(_mk("B1C-IDENTIFIER-REPORT-EXISTS", False, "missing/invalid B1C identifier report"))
    else:
        checks.append(_mk("B1C-IDENTIFIER-REPORT-EXISTS", True, "B1C identifier report exists"))
        sm = b1c_doc.get("summary") or {}
        cur_sha = ((b1c_doc.get("cli") or {}).get("current") or {}).get("sha256")
        sha_errs = check_cli_sha_alignment({"B1C.identifier.current.sha256": cur_sha}, cli_sha)
        errs: list[str] = []
        fixed_ids, e = _case_ids(b1c_doc.get("fixed_cases"))
        errs += e
        mt_ids, e = _case_ids(b1c_doc.get("metamorphic_cases"))
        errs += e
        fi_ids, e = _case_ids(b1c_doc.get("fault_injection_cases"))
        errs += e
        if fixed_ids != [f"C{i:02d}" for i in range(1, 26)]:
            errs.append(f"fixed IDs unexpected: {fixed_ids[:5]}... count={len(fixed_ids)}")
        if mt_ids != [f"MT{i:02d}" for i in range(1, 13)]:
            errs.append(f"metamorphic IDs unexpected count={len(mt_ids)}")
        if fi_ids != [f"FI{i:02d}" for i in range(1, 13)]:
            errs.append(f"fault-injection IDs unexpected count={len(fi_ids)}")
        fixed_cases = b1c_doc.get("fixed_cases") or []
        mt_cases = b1c_doc.get("metamorphic_cases") or []
        fi_cases = b1c_doc.get("fault_injection_cases") or []
        fixed_pass = sum(1 for c in fixed_cases if isinstance(c, dict) and c.get("ok") is True)
        mt_pass = sum(1 for c in mt_cases if isinstance(c, dict) and c.get("ok") is True)
        fi_pass = sum(1 for c in fi_cases if isinstance(c, dict) and c.get("ok") is True)
        if len(fixed_cases) == 25 and fixed_pass != 25:
            errs.append(f"fixed passed recomputed={fixed_pass}/25")
        if len(mt_cases) == 12 and mt_pass != 12:
            errs.append(f"metamorphic passed recomputed={mt_pass}/12")
        if len(fi_cases) == 12 and fi_pass != 12:
            errs.append(f"fault_injection passed recomputed={fi_pass}/12")
        b04_cases = b1c_doc.get("b04_historical_cases") or []
        b04_ids = [str(c.get("case_id")) for c in b04_cases if isinstance(c, dict)]
        if len(b04_cases) != 21 or len(set(b04_ids)) != 21:
            errs.append(f"b04_historical_cases len={len(b04_cases)} unique={len(set(b04_ids))} != 21")
        cls_counts = Counter(str(c.get("classification")) for c in b04_cases if isinstance(c, dict))
        b04_summary = sm.get("b04_historical") or {}
        if dict(cls_counts) != b04_summary.get("counts_by_classification"):
            errs.append(
                f"b04 counts stored={b04_summary.get('counts_by_classification')} recomputed={dict(cls_counts)}"
            )
        baseline_true = {str(c.get("case_id")) for c in b04_cases if isinstance(c, dict) and c.get("baseline_known_failure") is True}
        if baseline_true != baseline_b04_ids:
            errs.append(f"b04 baseline-known-failure IDs mismatch: {sorted(baseline_true ^ baseline_b04_ids)[:5]}")
        if b04_summary.get("regression") != 0 or b04_summary.get("harness_errors") != []:
            errs.append("b04 historical regression/harness_errors non-empty")
        checks.append(_mk(
            "B1C-IDENTIFIER-REPORT-INTEGRITY", not errs and not sha_errs,
            "B1C identifier cases complete/unique, pass counts recomputed, b04 classifications recomputed, CLI SHA matches"
            if not (errs or sha_errs) else "; ".join((errs + sha_errs)[:8]),
            {"errors": (errs + sha_errs)[:30]},
        ))
        checks.append(_mk(
            "B1C-IDENTIFIER-PASS",
            sm.get("ok") is True
            and cur_sha == cli_sha
            and (sm.get("fixed") or {}).get("passed") == 25
            and (sm.get("fixed") or {}).get("total") == 25
            and (sm.get("metamorphic") or {}).get("passed") == 12
            and (sm.get("metamorphic") or {}).get("total") == 12
            and (sm.get("fault_injection") or {}).get("passed") == 12
            and (sm.get("fault_injection") or {}).get("total") == 12
            and (sm.get("b04_historical") or {}).get("counts_by_classification", {}).get("EXPECTED_REPAIR") == 14
            and (sm.get("b04_historical") or {}).get("regression") == 0
            and (sm.get("round2") or {}).get("ok") is True
            and (sm.get("round2") or {}).get("fixed", {}).get("passed") == 17
            and (sm.get("round2") or {}).get("metamorphic", {}).get("passed") == 9
            and (sm.get("round2") or {}).get("fault_injection", {}).get("passed") == 6,
            f"Batch 1C identifier acceptance: fixed=25/25 mt=12/12 fi=12/12 b04={((sm.get('b04_historical') or {}).get('counts_by_classification'))} round2_ok={((sm.get('round2') or {}).get('ok'))}",
        ))
    if not isinstance(r2_doc, dict):
        checks.append(_mk("B1C-ROUND2-REPORT-EXISTS", False, "missing/invalid B1C Round2 report"))
        return checks
    checks.append(_mk("B1C-ROUND2-REPORT-EXISTS", True, "B1C Round2 report exists"))
    sm = r2_doc.get("summary") or {}
    cur_sha = ((r2_doc.get("cli") or {}).get("current") or {}).get("sha256")
    sha_errs = check_cli_sha_alignment({"B1C.round2.current.sha256": cur_sha}, cli_sha)
    errs: list[str] = []
    fixed_ids, e = _case_ids(r2_doc.get("fixed_cases"))
    errs += e
    mt_ids, e = _case_ids(r2_doc.get("metamorphic_cases"))
    errs += e
    fi_ids, e = _case_ids(r2_doc.get("fault_injection_cases"))
    errs += e
    if fixed_ids != [f"R2-C{i:02d}" for i in range(1, 18)]:
        errs.append(f"round2 fixed IDs unexpected count={len(fixed_ids)}")
    if mt_ids != [f"MT-R2-{i:02d}" for i in range(1, 10)]:
        errs.append(f"round2 metamorphic IDs unexpected count={len(mt_ids)}")
    if fi_ids != [f"FI-R2-{i:02d}" for i in range(1, 7)]:
        errs.append(f"round2 FI IDs unexpected count={len(fi_ids)}")
    fixed_cases = r2_doc.get("fixed_cases") or []
    mt_cases = r2_doc.get("metamorphic_cases") or []
    fi_cases = r2_doc.get("fault_injection_cases") or []
    if not (len(fixed_cases) == 17 and all(isinstance(c, dict) and c.get("ok") is True for c in fixed_cases)):
        errs.append("round2 fixed not all 17 ok")
    if not (len(mt_cases) == 9 and all(isinstance(c, dict) and c.get("ok") is True for c in mt_cases)):
        errs.append("round2 metamorphic not all 9 ok")
    if not (len(fi_cases) == 6 and all(isinstance(c, dict) and c.get("ok") is True for c in fi_cases)):
        errs.append("round2 fault injection not all 6 ok")
    neg = r2_doc.get("round1_negative_control") or {}
    if neg.get("all_expose_bug") is not True:
        errs.append("round1 negative control all_expose_bug not true")
    checks.append(_mk(
        "B1C-ROUND2-REPORT-INTEGRITY", not errs and not sha_errs,
        "B1C Round2 fixed/metamorphic/fault-injection case IDs complete/unique, all pass, CLI SHA matches"
        if not (errs or sha_errs) else "; ".join((errs + sha_errs)[:8]),
        {"errors": (errs + sha_errs)[:30]},
    ))
    checks.append(_mk(
        "B1C-ROUND2-PASS",
        sm.get("ok") is True
        and cur_sha == cli_sha
        and (sm.get("fixed") or {}).get("passed") == 17
        and (sm.get("metamorphic") or {}).get("passed") == 9
        and (sm.get("fault_injection") or {}).get("passed") == 6
        and (sm.get("round1_negative_control") or {}).get("all_four_forms_expose_bug") is True,
        f"Batch 1C Round2: fixed=17/17 mt=9/9 fi=6/6 round1_control=True",
    ))
    return checks


def legacy_report_status(legacy_doc: Any, cli_sha: str | None) -> dict[str, Any]:
    """Assess a historical Batch 1C compat report without ever treating it as current evidence."""
    if not isinstance(legacy_doc, dict):
        return {"present": False, "status": "MISSING", "candidate_sha256": None, "is_current_candidate": False}
    candidate = (
        ((legacy_doc.get("clis") or {}).get("current") or {}).get("sha256")
        or (legacy_doc.get("summary") or {}).get("current_cli_sha256")
        or legacy_doc.get("cli_sha256")
    )
    is_current = isinstance(candidate, str) and candidate == cli_sha
    summary = legacy_doc.get("summary") if isinstance(legacy_doc.get("summary"), dict) else legacy_doc
    errors = legacy_doc.get("errors") or summary.get("errors") or []
    return {
        "present": True,
        "status": "CURRENT_CANDIDATE" if is_current else "STALE_CANDIDATE_SUPERSEDED",
        "candidate_sha256": candidate,
        "current_candidate_sha256": cli_sha,
        "is_current_candidate": is_current,
        "legacy_ok": summary.get("ok"),
        "legacy_error_count": len(errors) if isinstance(errors, list) else None,
        "historical_evidence_only": True,
        "cannot_be_final_evidence": True,
        "reason": (
            "Batch 1C compat expects exactly 15 drift items and 569/204 raw counts; "
            "Batch 1D intentionally adds 140 authorized drift transitions (123 B03 diagnostics + "
            "4 B03 empty-filter diagnostics + 13 non-SQLite dialect-A diagnostics) while all "
            "B04 / B1C fixed regression suites pass 100%. Its historical 15 transitions are re-verified "
            "as a subset of the Batch 1D authorized drift set. This report is read-only and never "
            "overwritten or counted as current-candidate evidence."
        ),
    }


def run_validation(
    docs: dict[str, Any],
    cli_sha: str | None,
    baseline_b03_ids: set[str],
    baseline_b04_ids: set[str],
) -> list[dict[str, Any]]:
    """Validate in-memory report documents; returns all compatibility checks."""
    checks: list[dict[str, Any]] = []
    checks.append(_mk(
        "CLI-EXISTS",
        isinstance(docs.get("cli_path"), Path) and docs["cli_path"].is_file()
        and re.fullmatch(r"[0-9a-f]{64}", cli_sha or "") is not None,
        f"candidate CLI exists: {docs.get('cli_path')} sha256={cli_sha}",
    ))
    hist_status = docs.get("historical_1c_status") or {}
    checks.append(_mk(
        "HISTORICAL-1C-CLI-OK",
        hist_status.get("status") == "OK",
        f"frozen Batch 1C final CLI SHA256 verified: {HIST_1C_FINAL_SHA}",
        hist_status,
    ))
    frozen_sets_ok = len(baseline_b03_ids) == 204 and len(baseline_b04_ids) == 14
    checks.append(_mk(
        "FROZEN-1A-BASELINE-COUNTS", frozen_sets_ok,
        f"frozen baseline B03={len(baseline_b03_ids)} B04={len(baseline_b04_ids)}",
    ))
    checks.append(_mk(
        "FROZEN-BASELINE-SHA256",
        BASELINE_PATH.is_file() and sha256_file(BASELINE_PATH) == FROZEN_BASELINE_SHA256,
        f"frozen baseline sha256={sha256_file(BASELINE_PATH) if BASELINE_PATH.is_file() else None} expected={FROZEN_BASELINE_SHA256}",
    ))
    b1a = docs.get("b1a")
    b03 = docs.get("b03")
    b1b = docs.get("b1b")
    closure = docs.get("closure")
    b1c = docs.get("b1c")
    b1c_r2 = docs.get("b1c_r2")
    legacy = docs.get("legacy")
    checks += validate_b03_document(b03, cli_sha, baseline_b03_ids)
    checks += validate_b1a_document(b1a, cli_sha, baseline_b03_ids, baseline_b04_ids, b03)
    checks += validate_b1b_document(b1b, cli_sha, baseline_b03_ids)
    checks += validate_closure_document(closure, cli_sha)
    checks += validate_b1c_documents(b1c, b1c_r2, cli_sha, baseline_b04_ids)
    legacy_info = legacy_report_status(legacy, cli_sha)
    legacy_ok = (
        legacy_info["present"] is True
        and legacy_info["candidate_sha256"] != cli_sha
        and legacy_info["status"] == "STALE_CANDIDATE_SUPERSEDED"
        and legacy_info["is_current_candidate"] is False
        and legacy_info["historical_evidence_only"] is True
    )
    checks.append(_mk(
        "LEGACY-B1C-REPORT-STALE-ISOLATED", legacy_ok,
        f"legacy Batch 1C compat report is read-only historical evidence pointing to candidate "
        f"{legacy_info.get('candidate_sha256')}, different from current candidate {cli_sha}; never counted as final evidence",
        legacy_info,
    ))
    # Global SHA alignment across every report identity actually present.
    identity_map: dict[str, Any] = {}
    if isinstance(b1a, dict):
        identity_map["b1a.cli_sha256"] = b1a.get("cli_sha256")
    if isinstance(b03, dict):
        identity_map["b03.metadata.cli_sha256"] = (b03.get("metadata") or {}).get("cli_sha256")
    if isinstance(b1b, dict):
        identity_map["b1b.cli_sha256"] = b1b.get("cli_sha256")
        identity_map["b1b.round5a_r2.cli_sha256"] = (b1b.get("round5a_r2") or {}).get("cli_sha256")
        identity_map["b1b.round5b.cli_sha256"] = (b1b.get("round5b") or {}).get("cli_sha256")
        identity_map["b1b.batch1b_closure.cli_sha256"] = (b1b.get("batch1b_closure") or {}).get("cli_sha256")
    if isinstance(closure, dict):
        identity_map["closure.cli_sha256"] = closure.get("cli_sha256")
    if isinstance(b1c, dict):
        identity_map["b1c.current.sha256"] = ((b1c.get("cli") or {}).get("current") or {}).get("sha256")
    if isinstance(b1c_r2, dict):
        identity_map["b1c_round2.current.sha256"] = ((b1c_r2.get("cli") or {}).get("current") or {}).get("sha256")
    sha_errs = check_cli_sha_alignment(identity_map, cli_sha)
    checks.append(_mk(
        "ALL-REPORTS-CLI-SHA-ALIGNED", not sha_errs and len(identity_map) == 9,
        f"all {len(identity_map)} report CLI identities match candidate {cli_sha}" if not sha_errs
        else "; ".join(sha_errs[:10]),
        {"identities": identity_map, "errors": sha_errs},
    ))
    return checks


def direct_cli_checks(cli: Path, cli_sha: str | None) -> list[dict[str, Any]]:
    checks: list[dict[str, Any]] = []
    spot_errors: list[str] = []
    for label, src in (("T05", T05_D1_SRC), ("T08", T08_D1_SRC)):
        no_schema = run_cli(cli, src)
        with_schema = run_cli(cli, src, schema=FULL_T_SCHEMA)
        if not (
            no_schema["rc"] == 1
            and no_schema["stdout"] == ""
            and no_schema["code"] == "schema_required_for_overwrite"
        ):
            spot_errors.append(f"{label} no-schema rc={no_schema['rc']} code={no_schema['code']}")
        if not (
            with_schema["rc"] == 0
            and "amount" in with_schema["stdout"]
            and not re.search(r"SELECT\s+\*,", with_schema["stdout"])
        ):
            spot_errors.append(f"{label} with-schema rc={with_schema['rc']} sql={with_schema['stdout'][:120]!r}")
    checks.append(_mk(
        "NEW-B03-4-CLI-VERIFIED", not spot_errors,
        f"4 new D1 T05/T08-C02 cases: without schema rejected with schema_required_for_overwrite; with schema compiles safe projection; errors={spot_errors}",
        {"errors": spot_errors},
    ))
    plain = run_cli(cli, OPEN_OVERWRITE_SRC)
    empty = run_cli(cli, OPEN_OVERWRITE_SRC, schema='{"tables":[]}')
    full = run_cli(cli, OPEN_OVERWRITE_SRC, schema=FULL_T_SCHEMA)
    same_diag = bool(
        plain["rc"] == 1 and empty["rc"] == 1
        and plain["stdout"] == "" and empty["stdout"] == ""
        and plain["code"] == "schema_required_for_overwrite"
        and empty["code"] == "schema_required_for_overwrite"
        and plain["diag"] and empty["diag"]
        and plain["diag"].get("message") == empty["diag"].get("message")
        and plain["diag"].get("hint") == empty["diag"].get("hint")
        and plain["diag"].get("span") == empty["diag"].get("span")
    )
    full_ok = bool(
        full["rc"] == 0
        and "amount * 2 AS amount" in full["stdout"]
        and "SELECT\n  *" not in full["stdout"]
    )
    checks.append(_mk(
        "EMPTY-CATALOG-EQUIVALENT-REPLACEMENT", same_diag and full_ok,
        "empty catalog {'tables':[]} and no schema both produce identical schema_required_for_overwrite (rc=1, empty SQL); full schema compiles explicit safe projection (rc=0)",
        {
            "replaces_frozen_ids": sorted(EMPTY_CATALOG_REPLACED_IDS),
            "plain_rc": plain["rc"], "plain_code": plain["code"],
            "empty_rc": empty["rc"], "empty_code": empty["code"],
            "full_rc": full["rc"], "full_sql": full["stdout"],
        },
    ))
    return checks


def mutation_self_tests(
    docs: dict[str, Any],
    cli_sha: str | None,
    baseline_b03_ids: set[str],
    baseline_b04_ids: set[str],
) -> list[dict[str, Any]]:
    """NB01 negative mutation self-checks: every injected corruption must be detected."""
    results: list[dict[str, Any]] = []

    def baseline_ok(doc_set: dict[str, Any]) -> bool:
        cs = run_validation(doc_set, cli_sha, baseline_b03_ids, baseline_b04_ids)
        return all(c["ok"] for c in cs)

    control_ok = baseline_ok(copy.deepcopy(docs))

    def run_mutation(mid: str, title: str, mutate: Any, expected_failed: tuple[str, ...]) -> None:
        try:
            mutated = copy.deepcopy(docs)
            mutate(mutated)
            cs = run_validation(mutated, cli_sha, baseline_b03_ids, baseline_b04_ids)
            failed = {c["id"] for c in cs if not c["ok"]}
            detected = bool(set(expected_failed) & failed)
            results.append({
                "id": mid,
                "title": title,
                "control_ok": control_ok,
                "mutated_failed_ids": sorted(failed),
                "expected_failed_any": list(expected_failed),
                "fault_detected": detected,
                "ok": bool(control_ok and detected),
            })
        except Exception as exc:  # noqa: BLE001
            results.append({
                "id": mid, "title": title, "control_ok": control_ok,
                "fault_detected": False, "exception": f"{type(exc).__name__}: {exc}", "ok": False,
            })

    def mut_zero_cli(d: dict[str, Any]) -> None:
        zero = "0" * 64
        if isinstance(d.get("b1a"), dict):
            d["b1a"]["cli_sha256"] = zero
        if isinstance(d.get("b03"), dict):
            d["b03"]["metadata"]["cli_sha256"] = zero
        if isinstance(d.get("b1b"), dict):
            d["b1b"]["cli_sha256"] = zero
        if isinstance(d.get("closure"), dict):
            d["closure"]["cli_sha256"] = zero
        if isinstance(d.get("b1c"), dict):
            d["b1c"]["cli"]["current"]["sha256"] = zero
        if isinstance(d.get("b1c_r2"), dict):
            d["b1c_r2"]["cli"]["current"]["sha256"] = zero

    def mut_delete_b03c(d: dict[str, Any]) -> None:
        if isinstance(d.get("b1a"), dict):
            d["b1a"]["results"] = [
                r for r in d["b1a"].get("results", []) if r.get("case_id") != "B03C-CTAS"
            ]
        if isinstance(d.get("b03"), dict):
            entries = ((d["b03"].get("b03_ledger") or {}).get("entries") or [])
            d["b03"]["b03_ledger"]["entries"] = [
                e for e in entries if e.get("case_id") != "B03C-CTAS"
            ]

    def mut_wrong_field(d: dict[str, Any]) -> None:
        if isinstance(d.get("b03"), dict):
            for e in ((d["b03"].get("b03_ledger") or {}).get("entries") or []):
                if e.get("case_id") == "D0-OPEN-T01-C02-VIEW":
                    comp = (e.get("without_schema_actual") or {}).get("compile_a") or {}
                    diag = comp.get("diag") or {}
                    if isinstance(diag.get("message"), str):
                        diag["message"] = diag["message"].replace(
                            "field 'amount'", "field 'wrong_field'"
                        )
        if isinstance(d.get("b1a"), dict):
            for r in d["b1a"].get("results", []):
                if r.get("case_id") == "D0-OPEN-T01-C02-VIEW":
                    r["detail"] = str(r.get("detail") or "").replace(
                        "field 'amount'", "field 'wrong_field'"
                    )

    run_mutation(
        "NB01-MUTATION-CLI-SHA-ZERO", "all report CLI SHA256 replaced with 64 zeros",
        mut_zero_cli,
        ("ALL-REPORTS-CLI-SHA-ALIGNED", "B1A-CLI-SHA-MATCH", "B03-CLI-SHA-MATCH", "B1B-CLI-SHA-MATCH", "B1C-IDENTIFIER-REPORT-INTEGRITY"),
    )
    run_mutation(
        "NB01-MUTATION-DELETE-B03C-CTAS", "delete B03C-CTAS actual result/ledger entry while keeping counts",
        mut_delete_b03c,
        ("B1A-RESULTS-INTEGRITY", "B03-LEDGER-IDS-COMPLETE", "B03-MODE-INTEGRITY", "B03-LEDGER-SPLIT"),
    )
    run_mutation(
        "NB01-MUTATION-WRONG-FIELD", "diagnostic code stays correct but field becomes wrong_field",
        mut_wrong_field,
        ("B1A-DRIFT-REAL-DIAGNOSTICS", "B03-DIAGNOSTICS-FIELD-TARGET"),
    )
    return results


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--cli", default=str(ROOT / "_build" / "cli-batch1d-r2" / "moonprql.exe"))
    p.add_argument("--b1a-report", default=str(ROOT / "_build" / "batch1d-r2-b1a-baseline.json"))
    p.add_argument("--b1b-report", default=str(ROOT / "_build" / "batch1d-r2-b1b-schema-default.json"))
    p.add_argument("--b1b-closure-report", default=str(ROOT / "_build" / "batch1d-r2-b1b-closure.json"))
    p.add_argument("--b03-report", default=str(ROOT / "_build" / "batch1d-r2-open-identity-report.json"))
    p.add_argument("--b1c-identifier-report", default=str(ROOT / "_build" / "batch1d-r2-b1c-identifier.json"))
    p.add_argument("--b1c-round2-report", default=str(ROOT / "_build" / "batch1d-r2-b1c-round2.json"))
    p.add_argument(
        "--legacy-b1c-compat-report",
        default=str(ROOT / "_build" / "batch1d-b1c-baseline-compat.json"),
        help="optional superseded Batch 1C compat report (read-only historical evidence, never current evidence)",
    )
    p.add_argument("--out", default=str(ROOT / "_build" / "batch1d-r2-baseline-compat.json"))
    args = p.parse_args(argv)

    cli = Path(args.cli)
    cli_exists = cli.is_file()
    cli_sha = sha256_file(cli) if cli_exists else None
    baseline_b03_ids, baseline_b04_ids = frozen_baseline_sets()
    hist_ok = HIST_1C_FINAL.is_file() and sha256_file(HIST_1C_FINAL) == HIST_1C_FINAL_SHA
    hist_status = {
        "status": "OK" if hist_ok else ("HASH_MISMATCH" if HIST_1C_FINAL.is_file() else "MISSING"),
        "path": str(HIST_1C_FINAL),
        "expected_sha256": HIST_1C_FINAL_SHA,
        "actual_sha256": sha256_file(HIST_1C_FINAL) if HIST_1C_FINAL.is_file() else None,
    }
    paths = {
        "b1a": Path(args.b1a_report),
        "b03": Path(args.b03_report),
        "b1b": Path(args.b1b_report),
        "closure": Path(args.b1b_closure_report),
        "b1c": Path(args.b1c_identifier_report),
        "b1c_r2": Path(args.b1c_round2_report),
        "legacy": Path(args.legacy_b1c_compat_report),
    }
    docs: dict[str, Any] = {
        "cli_path": cli,
        "historical_1c_status": hist_status,
    }
    input_hashes: dict[str, Any] = {}
    for key, path in paths.items():
        if path.is_file():
            try:
                docs[key] = load_json(path)
                input_hashes[key] = {
                    "path": str(path),
                    "exists": True,
                    "sha256": sha256_file(path),
                    "size": path.stat().st_size,
                }
            except Exception as exc:  # noqa: BLE001
                docs[key] = None
                input_hashes[key] = {
                    "path": str(path), "exists": True, "sha256": None,
                    "error": f"{type(exc).__name__}: {exc}",
                }
        else:
            docs[key] = None
            input_hashes[key] = {"path": str(path), "exists": False, "sha256": None}

    checks = run_validation(docs, cli_sha, baseline_b03_ids, baseline_b04_ids)
    checks += direct_cli_checks(cli, cli_sha)
    mutations = mutation_self_tests(docs, cli_sha, baseline_b03_ids, baseline_b04_ids)
    for m in mutations:
        checks.append(_mk(
            m["id"], m.get("ok") is True,
            f"{m['title']}: control_ok={m.get('control_ok')} fault_detected={m.get('fault_detected')} "
            f"failed={m.get('mutated_failed_ids')}",
            m,
        ))
    failed = [c for c in checks if not c["ok"]]
    legacy_info = next((c.get("evidence") for c in checks if c["id"] == "LEGACY-B1C-REPORT-STALE-ISOLATED"), None)
    summary = {
        "ok": not failed,
        "checks_total": len(checks),
        "checks_passed": len(checks) - len(failed),
        "failed_ids": [c["id"] for c in failed],
        "b1a_authorized_drift": 155,
        "b03_ledger_schema_required": 123,
        "b03_ledger_open_documented": 81,
        "b03_new_empty_filter_diagnostics": 4,
        "b04_target_collision_diagnostics": 14,
        "dialect_a_new_diagnostics": 13,
        "dialect_sqlite_b_diagnostic": 1,
        "empty_catalog_replaced_ids": sorted(EMPTY_CATALOG_REPLACED_IDS),
        "legacy_batch1c_compat_report": legacy_info,
        "mutation_self_tests_passed": sum(1 for m in mutations if m.get("ok")),
        "mutation_self_tests_total": len(mutations),
        "current_cli": str(cli),
        "current_cli_sha256": cli_sha,
        "historical_1c_final_sha256": HIST_1C_FINAL_SHA,
    }
    report = {
        "schema_version": 2,
        "kind": "batch1d-round2-baseline-compat",
        "cli": str(cli),
        "cli_sha256": cli_sha,
        "sqlite_version": sqlite3.sqlite_version,
        "summary": summary,
        "checks": checks,
        "mutation_self_tests": mutations,
        "inputs": input_hashes,
        "frozen_baseline_sha256": FROZEN_BASELINE_SHA256,
        "write_policy": "never overwrite non-batch1d-r2-* historical reports",
    }
    out = Path(args.out)
    if not out.is_absolute():
        out = ROOT / out
    if out.name in PROTECTED_REPORT_NAMES or not out.name.startswith("batch1d-r2-"):
        raise SystemExit(
            f"refusing to write compatibility report to protected/non-R2 path: {out} "
            "(R2 outputs must be named _build/batch1d-r2-*)"
        )
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n", encoding="utf-8", newline="\n")
    print(json.dumps(summary, ensure_ascii=False, indent=2))
    print(f"report written: {out}")
    return 0 if summary["ok"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
