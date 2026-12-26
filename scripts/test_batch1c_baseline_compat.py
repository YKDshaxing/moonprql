#!/usr/bin/env python3
"""Batch 1C Round 2 NB01 frozen-acceptance compatibility layer.

This module is an independent adapter around the frozen Batch 1A verifier,
baseline, contract harness (67 FI groups) and repair acceptance (51 RI
groups).  It never edits frozen inputs, historical CLIs or historical reports.

What it proves:
  1. Frozen integrity (verifier, baseline, harness, repair acceptance,
     snapshot and historical Batch 1B CLI hash).
  2. The historical Batch 1B CLI still passes the untouched legacy verifier,
     harness and repair acceptance (historical execution evidence).
  3. The current Round 2 candidate produces exactly the authorized per-ID
     transition set: 14 B04 IDs plus DIALECT-sql.sqlite-B, each independently
     re-compiled from its original PRQL to a real structured
     `target_identifier_collision` on target `sql.sqlite`, with non-zero exit
     code and zero executable SQL output.  All other 786 IDs follow the frozen
     baseline obligations with zero unexpected drift.
  4. In-memory compatibility evaluation lets the frozen 67 FI + 51 RI groups
     run against the current candidate.  Authorized transitions are explicitly
     reclassified; old-contract assertions superseded by the new collision
     contract are reported individually with replacement verifications.
  5. Seven mandatory compatibility self-tests prove the adapter rejects an
     unauthorized 16th drift, wrong diagnostic codes, missing authorized IDs,
     modified original inputs, missing/SHA-mismatched historical candidate,
     degraded controls, and reversion of the new candidate to the old silent
     error behavior.
"""

from __future__ import annotations

import argparse
import copy
import hashlib
import json
import os
import re
import sqlite3
import subprocess
import sys
import time
import traceback
from collections import Counter
from datetime import datetime
from pathlib import Path
from typing import Any

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parent.parent
SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

import test_sqlite_column_identity as T  # noqa: E402
import test_semantic_contract_harness as H  # noqa: E402
import test_semantic_repair_acceptance as R  # noqa: E402

# ---------------------------------------------------------------------------
# Frozen paths / hashes (from _build/batch1c-r2-snapshot-start.json)
# ---------------------------------------------------------------------------

DEFAULT_CURRENT_CLI = ROOT / "_build" / "cli-batch1c-r2" / "moonprql.exe"
DEFAULT_HISTORICAL_CLI = ROOT / "_build" / "cli-batch1b-final" / "moonprql.exe"
HISTORICAL_CLI_EXPECTED_SHA256 = (
    "e401e6fcf5cc923c1e6162e51f7f357a74046041300f453c933fe37b2711f064"
)
DEFAULT_ROUND1_CLI = ROOT / "_build" / "cli-batch1c" / "moonprql.exe"
ROUND1_CLI_EXPECTED_SHA256 = (
    "7be80b9cdb2584a9f44c58bd7e770bb887b0ef610722cb373e94d4ef264e2236"
)
SNAPSHOT_START = ROOT / "_build" / "batch1c-r2-snapshot-start.json"
SNAPSHOT_START_SHA256 = (
    "34f58664380144c7ff388cbc1540a01da7999d0d158f814f9fcb06f37311c205"
)
FROZEN_BASELINE = ROOT / "testdata" / "semantic-contracts" / "batch1a-known-failures.json"
FROZEN_VERIFIER = ROOT / "scripts" / "test_sqlite_column_identity.py"
FROZEN_HARNESS = ROOT / "scripts" / "test_semantic_contract_harness.py"
FROZEN_REPAIR = ROOT / "scripts" / "test_semantic_repair_acceptance.py"
FROZEN_FILES = {
    "scripts/test_sqlite_column_identity.py":
        "43a5049cf214f1bfa690826418d55c00325a6e6034b48d0cec6269fbf88fe430",
    "scripts/test_semantic_contract_harness.py":
        "569f8bc6fd8eb126ac67e5d7d789cdd5c71cfd40f45b811df0a70e0afb3a9df1",
    "scripts/test_semantic_repair_acceptance.py":
        "421c9ea1e45f3b4fbd8186d133304d1aa43bc99f4da397838b30d7442ee741a3",
    "scripts/test_sqlite_helper_isolation.py":
        "fc7a1fc930e6ca811d9f3ca4c5ff10f4d9da108ee8bc3cf4c21759ee3c22e3f5",
    "testdata/semantic-contracts/batch1a-known-failures.json":
        "8f7f0bb1977566166900e454cecfa26f9ce4f84858901c41ed14727e21970584",
}
DEFAULT_REPORT = ROOT / "_build" / "batch1c-r2-baseline-compat.json"
DEFAULT_CURRENT_801_REPORT = ROOT / "_build" / "batch1c-r2-compat-current-801.json"
DEFAULT_HIST_801_REPORT = ROOT / "_build" / "batch1c-r2-compat-hist-b1b-801.json"

# ---------------------------------------------------------------------------
# Authorized per-ID transition contract
# ---------------------------------------------------------------------------

SRC_B04_01 = "from t\nselect {x = id, X = amount}\n"
SRC_B04_02 = "from t\nselect {X = amount, x = id}\n"
SRC_B04_03 = "from t\nselect {id, amount, dept}\nderive {AMOUNT = amount * 2}\n"
SRC_DIALECT_B = "from t\nselect {x = id, X = amount}\n"

# Each entry is an explicit per-ID contract; no prefix matching is used.
AUTH_SPECS: list[dict[str, Any]] = [
    {
        "case_id": "B04-01-MID-VIEW", "group": "b04",
        "original_prql": SRC_B04_01, "target": "sql.sqlite",
        "expected_pair": ["x", "X"], "frozen_failure_kind": "COLUMN_IDENTITY_MISMATCH",
        "legacy_classification": "CHANGED_FAILURE",
        "detail_prefix": "rc=1 stderr=error[target_identifier_collision]",
    },
    {
        "case_id": "B04-01-MID-CTAS", "group": "b04",
        "original_prql": SRC_B04_01, "target": "sql.sqlite",
        "expected_pair": ["x", "X"], "frozen_failure_kind": "COLUMN_IDENTITY_MISMATCH",
        "legacy_classification": "CHANGED_FAILURE",
        "detail_prefix": "rc=1 stderr=error[target_identifier_collision]",
    },
    {
        "case_id": "B04-01-VIEW", "group": "b04",
        "original_prql": SRC_B04_01, "target": "sql.sqlite",
        "expected_pair": ["x", "X"], "frozen_failure_kind": "VALUE_MISMATCH",
        "legacy_classification": "CHANGED_FAILURE",
        "detail_prefix": "compile A rc=1 stderr=error[target_identifier_collision]",
    },
    {
        "case_id": "B04-01-CTAS", "group": "b04",
        "original_prql": SRC_B04_01, "target": "sql.sqlite",
        "expected_pair": ["x", "X"], "frozen_failure_kind": "VALUE_MISMATCH",
        "legacy_classification": "CHANGED_FAILURE",
        "detail_prefix": "compile A rc=1 stderr=error[target_identifier_collision]",
    },
    {
        "case_id": "B04-02-MID-VIEW", "group": "b04",
        "original_prql": SRC_B04_02, "target": "sql.sqlite",
        "expected_pair": ["X", "x"], "frozen_failure_kind": "COLUMN_IDENTITY_MISMATCH",
        "legacy_classification": "CHANGED_FAILURE",
        "detail_prefix": "rc=1 stderr=error[target_identifier_collision]",
    },
    {
        "case_id": "B04-02-MID-CTAS", "group": "b04",
        "original_prql": SRC_B04_02, "target": "sql.sqlite",
        "expected_pair": ["X", "x"], "frozen_failure_kind": "COLUMN_IDENTITY_MISMATCH",
        "legacy_classification": "CHANGED_FAILURE",
        "detail_prefix": "rc=1 stderr=error[target_identifier_collision]",
    },
    {
        "case_id": "B04-02-VIEW", "group": "b04",
        "original_prql": SRC_B04_02, "target": "sql.sqlite",
        "expected_pair": ["X", "x"], "frozen_failure_kind": "VALUE_MISMATCH",
        "legacy_classification": "CHANGED_FAILURE",
        "detail_prefix": "compile A rc=1 stderr=error[target_identifier_collision]",
    },
    {
        "case_id": "B04-02-CTAS", "group": "b04",
        "original_prql": SRC_B04_02, "target": "sql.sqlite",
        "expected_pair": ["X", "x"], "frozen_failure_kind": "VALUE_MISMATCH",
        "legacy_classification": "CHANGED_FAILURE",
        "detail_prefix": "compile A rc=1 stderr=error[target_identifier_collision]",
    },
    {
        "case_id": "B04-03-MID-VIEW", "group": "b04",
        "original_prql": SRC_B04_03, "target": "sql.sqlite",
        "expected_pair": ["amount", "AMOUNT"], "frozen_failure_kind": "COLUMN_IDENTITY_MISMATCH",
        "legacy_classification": "CHANGED_FAILURE",
        "detail_prefix": "rc=1 stderr=error[target_identifier_collision]",
    },
    {
        "case_id": "B04-03-MID-CTAS", "group": "b04",
        "original_prql": SRC_B04_03, "target": "sql.sqlite",
        "expected_pair": ["amount", "AMOUNT"], "frozen_failure_kind": "COLUMN_IDENTITY_MISMATCH",
        "legacy_classification": "CHANGED_FAILURE",
        "detail_prefix": "rc=1 stderr=error[target_identifier_collision]",
    },
    {
        "case_id": "B04-03-VIEW", "group": "b04",
        "original_prql": SRC_B04_03, "target": "sql.sqlite",
        "expected_pair": ["amount", "AMOUNT"], "frozen_failure_kind": "VALUE_MISMATCH",
        "legacy_classification": "CHANGED_FAILURE",
        "detail_prefix": "compile A rc=1 stderr=error[target_identifier_collision]",
    },
    {
        "case_id": "B04-03-CTAS", "group": "b04",
        "original_prql": SRC_B04_03, "target": "sql.sqlite",
        "expected_pair": ["amount", "AMOUNT"], "frozen_failure_kind": "VALUE_MISMATCH",
        "legacy_classification": "CHANGED_FAILURE",
        "detail_prefix": "compile A rc=1 stderr=error[target_identifier_collision]",
    },
    {
        "case_id": "B04-03-SELECT-VIEW", "group": "b04",
        "original_prql": SRC_B04_03, "target": "sql.sqlite",
        "expected_pair": ["amount", "AMOUNT"], "frozen_failure_kind": "SHAPE_MISMATCH",
        "legacy_classification": "CHANGED_FAILURE",
        "detail_prefix": "compile A rc=1 stderr=error[target_identifier_collision]",
    },
    {
        "case_id": "B04-03-SELECT-CTAS", "group": "b04",
        "original_prql": SRC_B04_03, "target": "sql.sqlite",
        "expected_pair": ["amount", "AMOUNT"], "frozen_failure_kind": "SHAPE_MISMATCH",
        "legacy_classification": "CHANGED_FAILURE",
        "detail_prefix": "compile A rc=1 stderr=error[target_identifier_collision]",
    },
    {
        "case_id": "DIALECT-sql.sqlite-B", "group": "dialect",
        "original_prql": SRC_DIALECT_B, "target": "sql.sqlite",
        "expected_pair": ["x", "X"], "frozen_failure_kind": None,
        "legacy_classification": "NEW_FAILURE",
        "detail_prefix": "rc=1 stderr=error[target_identifier_collision]",
    },
]
AUTH_BY_ID = {spec["case_id"]: spec for spec in AUTH_SPECS}
AUTH_B04_IDS = {s["case_id"] for s in AUTH_SPECS if s["group"] == "b04"}
AUTH_NEW_IDS = {s["case_id"] for s in AUTH_SPECS if s["group"] != "b04"}


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        while True:
            chunk = f.read(1024 * 1024)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def sha256_text(text: str) -> str:
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


def canon(value: Any) -> str:
    return json.dumps(value, sort_keys=True, ensure_ascii=False, separators=(",", ":"))


def check(cond: bool, msg: str) -> None:
    if not cond:
        raise AssertionError(msg)


def parse_last_json(text: str) -> Any:
    stripped = (text or "").strip()
    if not stripped:
        return None
    try:
        return json.loads(stripped)
    except Exception:
        pass
    for line in reversed(stripped.splitlines()):
        line = line.strip()
        if not line:
            continue
        try:
            return json.loads(line)
        except Exception:
            continue
    return None


def run_process(cmd: list[str], input_text: str | None = None, timeout: int = 120):
    try:
        proc = subprocess.run(
            cmd,
            input=None if input_text is None else input_text.encode("utf-8"),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=timeout,
            cwd=str(ROOT),
        )
        return {
            "cmd": cmd,
            "rc": proc.returncode,
            "stdout": proc.stdout.decode("utf-8", "replace"),
            "stderr": proc.stderr.decode("utf-8", "replace"),
            "timeout": False,
        }
    except subprocess.TimeoutExpired:
        return {
            "cmd": cmd, "rc": -124, "stdout": "", "stderr": "TIMEOUT", "timeout": True,
        }


def compile_json(cli: Path, source: str, target: str = "sql.sqlite") -> dict[str, Any]:
    cmd = [
        str(cli), "compile", "-t", target, "--no-signature",
        "--error-format", "json",
    ]
    proc = run_process(cmd, source)
    rc = proc["rc"]
    return {
        "cmd": cmd,
        "rc": rc,
        "stdout": proc["stdout"],
        "stderr": proc["stderr"],
        "sql": proc["stdout"].strip() if rc == 0 else "",
        "diag": parse_last_json(proc["stderr"]) if rc != 0 else None,
        "timeout": proc["timeout"],
    }


def validate_collision_observation(
    comp: dict[str, Any], expected_pair: list[str], target: str
) -> tuple[bool, list[str], dict[str, Any]]:
    """Independent strict verification of a real collision rejection."""
    errors: list[str] = []
    if not isinstance(comp, dict):
        return False, ["compile result is not an object"], {}
    if comp.get("timeout"):
        errors.append("compile timed out")
    rc = comp.get("rc")
    if not isinstance(rc, int) or rc == 0:
        errors.append(f"expected nonzero compile exit code, got {rc!r}")
    if (comp.get("sql") or "").strip():
        errors.append("rejected query emitted executable SQL stdout")
    if (comp.get("stdout") or "").strip():
        errors.append("rejected query wrote non-empty stdout")
    diag = comp.get("diag")
    if not isinstance(diag, dict):
        errors.append(f"stderr is not structured JSON diagnostic: {comp.get('stderr')!r}")
        return False, errors, {}
    code = diag.get("code")
    if code != "target_identifier_collision":
        errors.append(f"wrong diagnostic code: {code!r}")
    message = diag.get("message")
    if not isinstance(message, str):
        errors.append("diagnostic message not string")
        message = ""
    for needle in (
        "SQLite", target, "ASCII case-insensitively", "independently addressable",
    ):
        if needle not in message:
            errors.append(f"message missing {needle!r}")
    a, b = expected_pair
    if not (f"'{a}'" in message and f"'{b}'" in message):
        errors.append(f"message does not name conflict pair {expected_pair!r}")
    hint = diag.get("hint")
    if not isinstance(hint, str) or not hint.strip():
        errors.append("missing alias hint")
    else:
        hl = hint.lower()
        if "distinct" not in hl or "alias" not in hl:
            errors.append(f"hint not suggesting distinct aliases: {hint!r}")
    span = diag.get("span")
    if not (
        isinstance(span, dict)
        and isinstance(span.get("start"), int)
        and isinstance(span.get("end"), int)
        and 0 <= span["start"] <= span["end"]
    ):
        errors.append(f"invalid diagnostic span: {span!r}")
    summary = {
        "diag_code": code,
        "message": message,
        "hint": hint,
        "span": span,
        "rc": rc,
        "sql_stdout_residue": (comp.get("stdout") or "").strip(),
        "sql_field_residue": (comp.get("sql") or "").strip(),
    }
    return not errors, errors, summary


def verify_authorized_spec(
    cli: Path,
    spec: dict[str, Any],
    *,
    prql_override: str | None = None,
    observation_override: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """Verify one authorized transition from its original PRQL via real CLI."""
    record: dict[str, Any] = {
        "case_id": spec["case_id"],
        "original_prql": spec.get("original_prql"),
        "prql_sha256": sha256_text(spec.get("original_prql") or ""),
        "target": spec.get("target"),
        "expected_pair": list(spec.get("expected_pair") or []),
        "frozen_failure_kind": spec.get("frozen_failure_kind"),
        "ok": False,
        "errors": [],
    }
    canonical_spec = AUTH_BY_ID.get(spec.get("case_id"))
    canonical_prql = canonical_spec["original_prql"] if canonical_spec is not None else None
    if prql_override is not None:
        if prql_override != canonical_prql:
            record["errors"].append("original_input_modified")
            return record
    if not isinstance(spec.get("original_prql"), str) or not spec["original_prql"].strip():
        record["errors"].append("missing_original_prql")
        return record
    if canonical_prql is None or spec["original_prql"] != canonical_prql:
        record["errors"].append("original_input_modified")
        return record
    pair = spec.get("expected_pair")
    target = spec.get("target")
    if not (isinstance(pair, list) and len(pair) == 2 and all(isinstance(x, str) and x for x in pair)):
        record["errors"].append("invalid_expected_conflict_pair")
        return record
    if target != "sql.sqlite":
        record["errors"].append(f"unexpected_target {target!r}")
    if observation_override is not None:
        comp = observation_override
    else:
        comp = compile_json(cli, spec["original_prql"], target or "sql.sqlite")
    ok, errors, diag_summary = validate_collision_observation(comp, pair, target or "sql.sqlite")
    record["observation"] = {
        "cmd": comp.get("cmd"),
        "rc": comp.get("rc"),
        "stderr": comp.get("stderr"),
        "stdout": comp.get("stdout"),
        **diag_summary,
    }
    if not ok:
        record["errors"].extend(errors)
    record["ok"] = not record["errors"]
    return record


def verify_candidate_transitions(
    cli: Path,
    results: list[T.CaseResult],
    *,
    fresh_specs: bool = True,
    observation_overrides: dict[str, dict[str, Any]] | None = None,
    prql_overrides: dict[str, str] | None = None,
) -> dict[str, Any]:
    """Verify all 15 authorized transitions appear with real structured diagnostics."""
    by_id = {r.case_id: r for r in results}
    records: list[dict[str, Any]] = []
    errors: list[str] = []
    for spec in AUTH_SPECS:
        cid = spec["case_id"]
        rec = verify_authorized_spec(
            cli,
            spec,
            prql_override=(prql_overrides or {}).get(cid),
            observation_override=(observation_overrides or {}).get(cid) if not fresh_specs else None,
        )
        res = by_id.get(cid)
        if res is None:
            rec["errors"].append("missing_authorized_case_result")
            rec["ok"] = False
        else:
            if res.status is not T.Status.COMPILE_REJECTED:
                rec["errors"].append(
                    f"authorized case reverted/incorrect status={res.status.value}"
                )
            if res.group != spec["group"]:
                rec["errors"].append(f"group changed: {res.group!r}")
            if res.contract != "INV-06":
                rec["errors"].append(f"contract changed: {res.contract!r}")
            if res.defect is not None:
                rec["errors"].append(f"compile rejection carries defect={res.defect!r}")
            detail = res.detail or ""
            if not detail.startswith(spec["detail_prefix"]):
                rec["errors"].append(f"detail prefix mismatch: {detail[:120]!r}")
            for needle in (
                "target_identifier_collision", "sql.sqlite",
                f"'{spec['expected_pair'][0]}'", f"'{spec['expected_pair'][1]}'",
                "ASCII case-insensitively", "independently addressable",
            ):
                if needle not in detail:
                    rec["errors"].append(f"detail missing {needle!r}")
            if spec["group"] == "b04" and "use distinct output aliases" not in detail:
                rec["errors"].append("detail missing distinct alias hint")
            for forbidden in ("sql", "sql_a", "sql_b"):
                if (res.notes or {}).get(forbidden):
                    rec["errors"].append(f"compile rejection notes carry {forbidden!r}")
        rec["ok"] = not rec["errors"]
        if not rec["ok"]:
            errors.append(f"{cid}: " + "; ".join(rec["errors"]))
        records.append(rec)
    return {
        "ok": not errors,
        "errors": errors,
        "records": records,
        "verified_count": sum(1 for r in records if r["ok"]),
    }


class CompatAuthorizationAdapter:
    """In-memory authorization wrapper for frozen evaluate_run/compare_baseline."""

    def __init__(
        self,
        frozen_baseline: dict[str, Any],
        seed_results: list[T.CaseResult],
        *,
        enabled: bool = True,
    ) -> None:
        self.frozen_baseline = frozen_baseline
        self.frozen_entries = {
            e["case_id"]: e for e in frozen_baseline.get("known_failures", [])
        }
        self.seed_canon = {r.case_id: canon(r.to_json()) for r in seed_results}
        self.enabled = enabled
        self._orig_compare = T.compare_baseline
        self.patch_count = 0
        self.authorized_call_count = 0

    def authorize(
        self,
        raw: dict[str, Any],
        results: list[T.CaseResult],
        baseline: dict[str, Any],
    ) -> dict[str, Any]:
        if not self.enabled or raw.get("baseline_invalid"):
            return raw
        baseline_entries = {
            e["case_id"]: e for e in baseline.get("known_failures", [])
            if isinstance(e, dict) and isinstance(e.get("case_id"), str)
        }
        by_id = {r.case_id: r for r in results}
        cls = dict(raw.get("classifications", {}))
        drift = list(raw.get("drift_errors", []))
        known_count = raw.get("known_failure_count", 0)
        authorized: list[dict[str, Any]] = []

        for spec in AUTH_SPECS:
            cid = spec["case_id"]
            res = by_id.get(cid)
            if res is None:
                continue
            if canon(res.to_json()) != self.seed_canon.get(cid):
                continue
            if cid in AUTH_B04_IDS:
                entry = self.frozen_entries.get(cid)
                if entry is None:
                    continue
                if canon(baseline_entries.get(cid)) != canon(entry):
                    continue
                if cls.get(cid) != "CHANGED_FAILURE":
                    continue
                prefix = f"CHANGED_FAILURE: {cid}:"
                matching = [e for e in drift if e.startswith(prefix)]
                if len(matching) != 1:
                    continue
                drift.remove(matching[0])
                cls[cid] = "KNOWN_FAILURE"
                known_count += 1
                authorized.append({
                    "case_id": cid,
                    "legacy_classification": "CHANGED_FAILURE",
                    "compat_classification": "KNOWN_FAILURE",
                    "transition": "frozen_known_failure_to_authorized_collision_rejection",
                    "frozen_failure_kind": spec["frozen_failure_kind"],
                    "observed_status": res.status.value,
                    "expected_pair": spec["expected_pair"],
                    "target": spec["target"],
                })
            else:
                if cid in baseline_entries:
                    continue
                if cls.get(cid) != "NEW_FAILURE":
                    continue
                expected_err = f"NEW_FAILURE: {cid} -> COMPILE_REJECTED (REQUIRED case did not match)"
                if expected_err not in drift:
                    continue
                drift.remove(expected_err)
                cls[cid] = "AUTHORIZED_CHANGE"
                authorized.append({
                    "case_id": cid,
                    "legacy_classification": "NEW_FAILURE",
                    "compat_classification": "AUTHORIZED_CHANGE",
                    "transition": "expected_match_to_authorized_collision_rejection",
                    "frozen_failure_kind": None,
                    "observed_status": res.status.value,
                    "expected_pair": spec["expected_pair"],
                    "target": spec["target"],
                })

        raw["classifications"] = cls
        raw["known_failure_count"] = known_count
        raw["drift_errors"] = drift
        raw["matched"] = (not drift) and (not raw.get("harness_failed"))
        raw["authorized_changes"] = authorized
        raw["authorized_change_count"] = len(authorized)
        if authorized:
            self.authorized_call_count += 1
        return raw

    def wrapped_compare(
        self,
        results: list[T.CaseResult],
        baseline: dict[str, Any],
        inventory_map: dict[str, str],
        obligations: dict[str, str],
        *,
        check_inventory: bool = True,
        upstream_available: bool = False,
    ) -> dict[str, Any]:
        raw = self._orig_compare(
            results, baseline, inventory_map, obligations,
            check_inventory=check_inventory,
            upstream_available=upstream_available,
        )
        return self.authorize(raw, results, baseline)

    def install(self) -> None:
        T.compare_baseline = self.wrapped_compare
        self.patch_count += 1

    def restore(self) -> None:
        T.compare_baseline = self._orig_compare
        self.patch_count -= 1


def classify_historical_cli(path: Path, expected_sha256: str) -> dict[str, Any]:
    if not path.is_file():
        return {
            "status": "MISSING", "path": str(path), "expected_sha256": expected_sha256,
            "actual_sha256": None, "usable": False,
        }
    actual = sha256_file(path)
    if actual != expected_sha256:
        return {
            "status": "HASH_MISMATCH", "path": str(path),
            "expected_sha256": expected_sha256, "actual_sha256": actual, "usable": False,
        }
    return {
        "status": "OK", "path": str(path), "expected_sha256": expected_sha256,
        "actual_sha256": actual, "usable": True,
    }


def verify_frozen_integrity() -> dict[str, Any]:
    errors: list[str] = []
    files: dict[str, Any] = {}
    for rel, expected in FROZEN_FILES.items():
        p = ROOT / rel
        actual = sha256_file(p) if p.is_file() else None
        ok = actual == expected
        files[rel] = {"expected": expected, "actual": actual, "ok": ok}
        if not ok:
            errors.append(f"frozen file hash mismatch: {rel}")
    snap_ok = SNAPSHOT_START.is_file() and sha256_file(SNAPSHOT_START) == SNAPSHOT_START_SHA256
    if not snap_ok:
        errors.append("start snapshot missing or hash mismatch")
    return {
        "ok": not errors,
        "errors": errors,
        "files": files,
        "snapshot": {
            "path": str(SNAPSHOT_START),
            "expected_sha256": SNAPSHOT_START_SHA256,
            "actual_sha256": sha256_file(SNAPSHOT_START) if SNAPSHOT_START.is_file() else None,
            "ok": snap_ok,
        },
    }


def run_logged(cmd: list[str], log_path: Path | str, timeout: int = 180) -> dict[str, Any]:
    started = time.time()
    proc = subprocess.run(
        cmd,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        timeout=timeout,
        cwd=str(ROOT),
    )
    out = proc.stdout.decode("utf-8", "replace")
    err = proc.stderr.decode("utf-8", "replace")
    Path(log_path).write_text(
        f"$ {' '.join(cmd)}\n--- STDOUT ---\n{out}\n--- STDERR ---\n{err}\n",
        encoding="utf-8",
    )
    return {
        "cmd": cmd,
        "rc": proc.returncode,
        "stdout_tail": out.splitlines()[-12:],
        "stderr_tail": err.splitlines()[-12:],
        "log_path": str(log_path),
        "elapsed_sec": round(time.time() - started, 3),
    }


def load_results_from_report(report_path: Path) -> list[T.CaseResult]:
    doc = json.loads(report_path.read_text(encoding="utf-8"))
    out: list[T.CaseResult] = []
    for r in doc["results"]:
        out.append(T.CaseResult(
            case_id=r["case_id"], group=r["group"], status=T.Status(r["status"]),
            contract=r["contract"], defect=r["defect"], detail=r["detail"],
            expected=r["expected"], observed=r["observed"], notes=r["notes"],
        ))
    return out


def raw_analysis(
    results: list[T.CaseResult],
    frozen_baseline: dict[str, Any],
    inventory: dict[str, str],
    obligations: dict[str, str],
    orig_compare,
) -> dict[str, Any]:
    raw = orig_compare(
        results, frozen_baseline, inventory, obligations,
        check_inventory=True, upstream_available=False,
    )
    cls = raw.get("classifications", {})
    changed = sorted(cid for cid, c in cls.items() if c == "CHANGED_FAILURE")
    new = sorted(cid for cid, c in cls.items() if c == "NEW_FAILURE")
    unexpected_pass = sorted(cid for cid, c in cls.items() if c == "UNEXPECTED_PASS")
    known = sorted(cid for cid, c in cls.items() if c == "KNOWN_FAILURE")
    expected_match = sorted(cid for cid, c in cls.items() if c == "EXPECTED_MATCH")
    unresolved = sorted(cid for cid, c in cls.items() if c == "UNRESOLVED")
    expected_known = set(AUTH_B04_IDS)
    expected_new = set(AUTH_NEW_IDS)
    checks = {
        "baseline_matched_false": raw.get("matched") is False,
        "baseline_valid": raw.get("baseline_invalid") is False,
        "changed_ids_exact": set(changed) == expected_known,
        "new_ids_exact": set(new) == expected_new,
        "unexpected_passes_empty": not unexpected_pass,
        "drift_error_count_15": len(raw.get("drift_errors", [])) == 15,
        "known_failure_count_204": raw.get("known_failure_count") == 204,
        "expected_match_count_569": raw.get("expected_match_count") == 569,
        "unresolved_count_13": raw.get("unresolved_count") == 13,
        "classifications_total_801": len(cls) == 801,
        "unchanged_known_204": len(known) == 204,
        "unchanged_expected_match_569": len(expected_match) == 569,
        "unchanged_unresolved_13": len(unresolved) == 13,
    }
    return {
        "raw": {
            "matched": raw.get("matched"),
            "baseline_invalid": raw.get("baseline_invalid"),
            "known_failure_count": raw.get("known_failure_count"),
            "expected_match_count": raw.get("expected_match_count"),
            "unresolved_count": raw.get("unresolved_count"),
            "classification_counts": dict(sorted(Counter(cls.values()).items())),
            "changed_failure_ids": changed,
            "new_failure_ids": new,
            "unexpected_pass_ids": unexpected_pass,
            "drift_errors": list(raw.get("drift_errors", [])),
            "classifications": cls,
        },
        "checks": checks,
        "ok": all(checks.values()),
        "unchanged_ids": {
            "authorized": sorted(AUTH_BY_ID),
            "known_failure_unchanged_count": len(known),
            "expected_match_unchanged_count": len(expected_match),
            "unresolved_unchanged_count": len(unresolved),
            "b04_controls": {
                cid: cls.get(cid)
                for cid in (
                    "B04-04-MID-VIEW", "B04-04-MID-CTAS", "B04-04-VIEW", "B04-04-CTAS",
                    "B04-01-INLINE", "B04-02-INLINE", "B04-03-INLINE",
                )
            },
        },
    }


def setup_current_harness(
    cli: Path, results: list[T.CaseResult], frozen_baseline: dict[str, Any],
    adapter: CompatAuthorizationAdapter,
) -> dict[str, Any]:
    bin_path = cli.resolve()
    inventory = T.static_inventory()
    obligations = T.static_obligations(inventory)
    H.CTX = H.Ctx(bin_path, T.Compiler(bin_path), inventory, obligations, frozen_baseline, results)
    ev = H.eval_full(results)
    return {
        "sanity_exit_code": ev.exit_code,
        "sanity_matched": bool(ev.baseline_diff and ev.baseline_diff.get("matched")),
        "authorized_change_count": (
            ev.baseline_diff.get("authorized_change_count") if ev.baseline_diff else None
        ),
    }


def setup_current_repair(
    cli: Path, results: list[T.CaseResult], frozen_baseline: dict[str, Any],
    adapter: CompatAuthorizationAdapter,
) -> dict[str, Any]:
    bin_path = cli.resolve()
    R.STATE.bin_path = bin_path
    R.STATE.baseline_sha = T.sha256_file(T.DEFAULT_BASELINE)
    R.STATE.inventory = T.static_inventory()
    R.STATE.obligations = T.static_obligations(R.STATE.inventory)
    R.STATE.baseline = frozen_baseline
    R.STATE.compiler = T.Compiler(bin_path)
    R.STATE.repair = R.RepairCompiler(bin_path)
    R.STATE.seed_results = results
    ev = R.eval_full(results)
    open_matrix_ids = {
        T.matrix_case_id(ds, "OPEN", t.code, c.code, method)
        for ds in T.DATASETS for t in T.T_OPS for c in T.CONSUMERS
        for method in ("VIEW", "CTAS")
    }
    open_mid_ids = {
        T.mid_case_id(ds, "OPEN", t.code, method)
        for ds in T.DATASETS for t in T.T_OPS for method in ("VIEW", "CTAS")
    }
    R.STATE.open_matrix_results = T.run_matrix(R.STATE.repair, open_matrix_ids, False)
    R.STATE.open_mid_results = T.run_mid(R.STATE.repair, open_mid_ids, False)
    R.STATE.b03_results = T.run_b03(R.STATE.repair)
    return {
        "sanity_exit_code": ev.exit_code,
        "sanity_matched": bool(ev.baseline_diff and ev.baseline_diff.get("matched")),
        "authorized_change_count": (
            ev.baseline_diff.get("authorized_change_count") if ev.baseline_diff else None
        ),
        "open_matrix_count": len(R.STATE.open_matrix_results),
        "open_mid_count": len(R.STATE.open_mid_results),
        "b03_count": len(R.STATE.b03_results),
    }


def run_frozen_tests(kind: str) -> list[dict[str, Any]]:
    records: list[dict[str, Any]] = []
    if kind == "harness":
        for code, title, fn in H.TESTS:
            started = time.time()
            try:
                detail = fn()
                records.append({
                    "code": code, "title": title, "status": "PASS",
                    "detail": str(detail), "error": None,
                    "elapsed_sec": round(time.time() - started, 3),
                })
            except Exception as exc:
                records.append({
                    "code": code, "title": title, "status": "FAIL",
                    "detail": None,
                    "error": f"{type(exc).__name__}: {exc}",
                    "elapsed_sec": round(time.time() - started, 3),
                })
    else:
        for code, title, category, fn in R.TESTS:
            started = time.time()
            try:
                detail = fn()
                records.append({
                    "code": code, "title": title, "category": category,
                    "status": "PASS", "detail": str(detail), "error": None,
                    "elapsed_sec": round(time.time() - started, 3),
                })
            except Exception as exc:
                records.append({
                    "code": code, "title": title, "category": category,
                    "status": "FAIL", "detail": None,
                    "error": f"{type(exc).__name__}: {exc}",
                    "elapsed_sec": round(time.time() - started, 3),
                })
    return records


HARNESS_SUPERSEDED: dict[str, dict[str, Any]] = {
    "FI-15": {
        "reason": (
            "Sub-assertion expected DIALECT-sql.sqlite-B (x/X projection under "
            "sql.sqlite) to remain MATCH; Round 2 contract requires real "
            "target_identifier_collision rejection. Independent shape checks in "
            "FI-15 still pass."
        ),
        "old_assertion": "sqlite_b.status is T.Status.MATCH",
        "error_pattern": "sqlite dialect probes MATCH",
        "replacement": "NB01-REPL-FI15",
    },
}
REPAIR_SUPERSEDED: dict[str, dict[str, Any]] = {
    "RI-14": {
        "reason": (
            "Old assertion expected B04-01-MID-VIEW to remain legacy "
            "COLUMN_IDENTITY_MISMATCH; Round 2 contract requires COMPILE_REJECTED "
            "with structured target_identifier_collision. B04-04 x/xx control "
            "still MATCH."
        ),
        "old_assertion": "B04-01-MID-VIEW.status is COLUMN_IDENTITY_MISMATCH",
        "error_pattern": "B04-01 must remain a known failure",
        "replacement": "NB01-REPL-RI14",
    },
    "RI-26": {
        "reason": (
            "Old assertion required all 26 dialect compile probes to succeed and "
            "MATCH; sqlite/B (x/X) must now reject with target_identifier_collision."
        ),
        "old_assertion": "all 26 dialogue probes compile ok and MATCH",
        "error_pattern": "sql.sqlite/B compile failed rc=1",
        "replacement": "NB01-REPL-RI26",
    },
    "RI-37": {
        "reason": (
            "Old full-801 positive injection included sqlite/B as a clean-query "
            "EXPECTED_MATCH control; under Round 2 sqlite/B is an authorized "
            "collision rejection, so that injected positive case is superseded."
        ),
        "old_assertion": "sqlite/B positive clean output leaves strict delta +0/-0",
        "error_pattern": "sqlite-B",
        "replacement": "NB01-REPL-RI37",
    },
    "RI-41": {
        "reason": (
            "Old control statistics hard-coded 570 MATCH / 218 failures / no "
            "COMPILE_REJECTED. Round 2 authorized transitions yield 569 MATCH, "
            "219 confirmed failures (204 B03 + 15 collision rejections), 13 unresolved."
        ),
        "old_assertion": "by_status MATCH=570 and 218 failures",
        "error_pattern": "COMPILE_REJECTED",
        "replacement": "NB01-REPL-RI41",
    },
    "RI-42": {
        "reason": (
            "Old statistics mutation expectations hard-coded pre-Round-2 counts "
            "(570 MATCH / 218 failures). Mutation logic is re-verified against "
            "the new 569/219/13 control distribution in replacement."
        ),
        "old_assertion": "statistics mutation absolute counts pre-Round-2",
        "error_pattern": "COMPILE_REJECTED",
        "replacement": "NB01-REPL-RI42",
    },
    "RI-46": {
        "reason": (
            "Old assertion required all 26 real dialect outputs to compile and "
            "succeed; sqlite/B must now reject with target_identifier_collision. "
            "The other 25 probes plus quoted SQLite B execution remain verified."
        ),
        "old_assertion": "all 26 real CLI dialect outputs compile ok and MATCH",
        "error_pattern": "sql.sqlite/B compile failed rc=1",
        "replacement": "NB01-REPL-RI46",
    },
}


def classify_suite_records(
    records: list[dict[str, Any]], superseded_map: dict[str, dict[str, Any]]
) -> dict[str, Any]:
    out_records = []
    passed = 0
    superseded = []
    unexpected = []
    for rec in records:
        r = dict(rec)
        if r["status"] == "PASS":
            passed += 1
        else:
            spec = superseded_map.get(r["code"])
            if spec is not None and spec["error_pattern"] in (r.get("error") or ""):
                r["status"] = "SUPERSEDED_WITH_REPLACEMENT"
                r["superseded_reason"] = spec["reason"]
                r["old_assertion"] = spec["old_assertion"]
                r["replacement"] = spec["replacement"]
                superseded.append({
                    "code": r["code"], "title": r["title"],
                    "old_assertion": spec["old_assertion"],
                    "reason": spec["reason"],
                    "replacement": spec["replacement"],
                    "observed_failure": r["error"],
                })
            else:
                r["status"] = "UNEXPECTED_FAILURE"
                unexpected.append({"code": r["code"], "error": r["error"]})
        out_records.append(r)
    return {
        "records": out_records,
        "attempted": len(records),
        "passed": passed,
        "superseded_count": len(superseded),
        "unexpected_failure_count": len(unexpected),
        "superseded": superseded,
        "unexpected_failures": unexpected,
    }


# ---------------------------------------------------------------------------
# Replacement verifications
# ---------------------------------------------------------------------------


def run_replacement_checks(
    current_cli: Path,
    results: list[T.CaseResult],
    frozen_baseline: dict[str, Any],
    transition_verification: dict[str, Any],
) -> list[dict[str, Any]]:
    replacements: list[dict[str, Any]] = []
    by_id = {r.case_id: r for r in results}

    def record(rid: str, replaces: list[str], fn) -> None:
        try:
            detail, extra = fn()
            replacements.append({
                "id": rid, "replaces": replaces, "ok": True,
                "detail": detail, "checks": extra,
            })
        except Exception as exc:
            replacements.append({
                "id": rid, "replaces": replaces, "ok": False,
                "detail": None,
                "error": f"{type(exc).__name__}: {exc}",
                "traceback": traceback.format_exc(limit=5),
            })

    # FI-15 replacement
    def repl_fi15():
        shape_cases = [
            ("SELECT id, amount * 2 AS amount, dept FROM t", False),
            ("SELECT COUNT(*) FROM t", False),
            ("SELECT '*' AS marker FROM t", False),
            ("SELECT id /* * */ FROM t", False),
            ("SELECT id, amount*2 AS amount FROM t", False),
            ("SELECT * FROM t", True),
            ("SELECT t.* FROM t", True),
            ('SELECT "t".* FROM "t"', True),
        ]
        for sql, expected in shape_cases:
            got = T.analyze_sql_shape(sql)["has_output_wildcard"]
            check(got is expected, f"shape {sql!r}: expected {expected}, got {got}")
        dialect_results = [r for r in results if r.group == "dialect"]
        check(len(dialect_results) == 26, f"dialect results={len(dialect_results)}")
        match_count = sum(1 for r in dialect_results if r.status is T.Status.MATCH)
        reject_count = sum(
            1 for r in dialect_results if r.status is T.Status.COMPILE_REJECTED
        )
        check(match_count == 25 and reject_count == 1,
              f"dialect status split match={match_count} reject={reject_count}")
        sqlite_a = by_id["DIALECT-sql.sqlite-A"]
        check(sqlite_a.status is T.Status.MATCH, "sqlite A not MATCH")
        check(sqlite_a.notes.get("has_output_wildcard") is True, "sqlite A wildcard")
        check("ENGINE_EXECUTED" in sqlite_a.notes.get("evidence", []), "sqlite A evidence")
        sqlite_b = by_id["DIALECT-sql.sqlite-B"]
        check(sqlite_b.status is T.Status.COMPILE_REJECTED, "sqlite B not rejected")
        b_rec = next(
            r for r in transition_verification["records"]
            if r["case_id"] == "DIALECT-sql.sqlite-B"
        )
        check(b_rec["ok"], f"sqlite B transition record not ok: {b_rec['errors']}")
        for res in dialect_results:
            if res.case_id.startswith("DIALECT-sql.sqlite-"):
                continue
            check(res.notes.get("engine_status") == "NOT_EXECUTED",
                  f"{res.case_id} engine status")
        return (
            "FI-15 shape checks unchanged; 25/26 dialect probes MATCH; "
            "sqlite/A MATCH+ENGINE_EXECUTED+wildcard; sqlite/B verified real "
            "target_identifier_collision rejection; 24 non-sqlite probes NOT_EXECUTED",
            {"shape_cases": len(shape_cases), "dialect_match": match_count,
             "dialect_authorized_reject": reject_count},
        )
    record("NB01-REPL-FI15", ["FI-15"], repl_fi15)

    # RI-14 replacement
    def repl_ri14():
        for cid in ("B04-04-MID-VIEW", "B04-04-MID-CTAS", "B04-04-VIEW", "B04-04-CTAS"):
            check(by_id[cid].status is T.Status.MATCH, f"{cid} control not MATCH")
        comp = compile_json(
            current_cli, "from t\nselect {x = id, xx = amount}\n", "sql.sqlite"
        )
        check(comp["rc"] == 0 and comp["sql"].strip(), f"distinct compile failed: {comp}")
        con = sqlite3.connect(":memory:")
        try:
            con.execute(
                "CREATE TABLE t(id INTEGER, amount INTEGER, dept TEXT);"
            )
            con.executemany(
                "INSERT INTO t VALUES (?,?,?)",
                [(1, 9, "A"), (2, 2, "A"), (3, 13, "B"), (4, 6, "B")],
            )
            cur = con.execute(comp["sql"])
            cols = [d[0] for d in cur.description]
            rows = [list(r) for r in cur.fetchall()]
        finally:
            con.close()
        check(cols == ["x", "xx"], f"distinct columns={cols}")
        check(rows == [[1, 9], [2, 2], [3, 13], [4, 6]], f"distinct rows={rows}")
        rec = next(
            r for r in transition_verification["records"]
            if r["case_id"] == "B04-01-MID-VIEW"
        )
        check(rec["ok"], f"B04-01-MID-VIEW transition: {rec['errors']}")
        return (
            "B04-04 x/xx controls still MATCH; distinct x/xx query compiles and "
            "executes real SQLite; B04-01-MID-VIEW now verified structured "
            "target_identifier_collision rejection",
            {"distinct_rows": rows},
        )
    record("NB01-REPL-RI14", ["RI-14"], repl_ri14)

    # RI-26 replacement
    def repl_ri26():
        verified = 0
        sqlite_b_verified = False
        compile_cache: dict[tuple[str, str], dict[str, Any]] = {}
        for target in T.DIALECT_TARGETS:
            for probe in ("A", "B"):
                source = T.DIALECT_SOURCES[probe]
                comp = compile_json(current_cli, source, target)
                compile_cache[(target, probe)] = comp
                if target == "sql.sqlite" and probe == "B":
                    ok, errs, _ = validate_collision_observation(
                        comp, ["x", "X"], "sql.sqlite"
                    )
                    check(ok, f"sqlite/B expected structured collision: {errs}")
                    sqlite_b_verified = True
                    continue
                check(comp["rc"] == 0 and comp["sql"].strip(),
                      f"{target}/{probe} compile failed rc={comp['rc']}")
                shape = T.verify_dialect_probe_shape(comp["sql"], probe, target)
                check(shape["status"] == "STRUCTURE_VERIFIED",
                      f"{target}/{probe} structure={shape['status']} {shape['findings']}")
                verified += 1
        dialect_results = [r for r in results if r.group == "dialect"]
        check(len(dialect_results) == 26, f"dialect results={len(dialect_results)}")
        match_results = [r for r in dialect_results if r.status is T.Status.MATCH]
        reject_results = [r for r in dialect_results if r.status is T.Status.COMPILE_REJECTED]
        check(len(match_results) == 25 and len(reject_results) == 1,
              f"seed dialect split match={len(match_results)} reject={len(reject_results)}")
        check(reject_results[0].case_id == "DIALECT-sql.sqlite-B",
              f"unexpected rejected dialect {reject_results[0].case_id}")
        sqlite_a = by_id["DIALECT-sql.sqlite-A"]
        check(sqlite_a.notes.get("engine_status") == "ENGINE_EXECUTED"
              and (sqlite_a.notes.get("engine_check") or {}).get("status") == "OK",
              f"sqlite A engine={sqlite_a.notes.get('engine_check')}")
        for res in match_results:
            if res.case_id.startswith("DIALECT-sql.sqlite-"):
                continue
            check(res.notes.get("engine_status") == "NOT_EXECUTED"
                  and res.notes.get("engine_executed") is False,
                  f"{res.case_id} engine evidence")
        return (
            f"{verified} non-sqlite-B probes compile+STRUCTURE_VERIFIED; "
            "25 dialect results MATCH (sqlite A ENGINE_EXECUTED, 24 non-sqlite "
            "NOT_EXECUTED); sqlite/B verified structured collision rejection",
            {"verified_probes": verified, "sqlite_b_verified": sqlite_b_verified},
        )
    record("NB01-REPL-RI26", ["RI-26"], repl_ri26)

    # RI-37 replacement
    def repl_ri37():
        details = []
        for target, probe, sql, engine in (
            ("sql.sqlite", "A", "SELECT a.id, a.amount * 2 AS amount, a.dept FROM t AS a", "CLEAN"),
            ("sql.postgres", "B", 'SELECT t.id AS x, t.amount AS "X" FROM t', None),
            ("sql.mysql", "B", "SELECT `a`.`id` AS `x`, `a`.`amount` AS `X` FROM `t` AS `a`", None),
        ):
            res, summary = R.run_dialect_positive_injection(
                target, probe, sql, label=f"nb01-full-positive-{target}-{probe}",
                expected_engine=engine,
            )
            check(res.status is T.Status.MATCH, f"{res.case_id} not MATCH")
            check(summary["baseline_exit"] == 0 and not summary["strict_added"]
                  and not summary["strict_removed"],
                  f"{res.case_id} positive summary={summary}")
            details.append(f"{res.case_id}:MATCH/EXPECTED_MATCH")
        b_rec = next(
            r for r in transition_verification["records"]
            if r["case_id"] == "DIALECT-sql.sqlite-B"
        )
        check(b_rec["ok"], f"sqlite B contract: {b_rec['errors']}")
        return (
            "3 non-sqlite-B full-801 positive injections still MATCH with baseline "
            "exit 0 and strict delta +0/-0; sqlite/B clean-query positive injection "
            "is superseded by verified target_identifier_collision rejection",
            {"positive_cases": details},
        )
    record("NB01-REPL-RI37", ["RI-37"], repl_ri37)

    # RI-41 replacement
    def repl_ri41():
        ev, st = R.stats_for(results, mode="baseline")
        cur = st["current_results"]
        frozen = st["frozen_baseline"]
        evs = st["evaluation"]
        check(st["partial"] is False, "control partial")
        check(cur["total"] == 801, f"total={cur['total']}")
        check(
            cur["by_status"] == {
                "MATCH": 569, "VALUE_MISMATCH": 162,
                "COLUMN_IDENTITY_MISMATCH": 42, "COMPILE_REJECTED": 15,
                "OPEN_QUESTION": 12, "NOT_RUN": 1,
            },
            f"by_status={cur['by_status']}",
        )
        check(
            cur["by_defect_and_status"] == {
                "B03": {"COLUMN_IDENTITY_MISMATCH": 42, "VALUE_MISMATCH": 162},
                "UNSPECIFIED": {"COMPILE_REJECTED": 15},
            },
            f"current defect x status={cur['by_defect_and_status']}",
        )
        check(cur["by_defect_total"] == {"B03": 204, "UNSPECIFIED": 15},
              f"current totals={cur['by_defect_total']}")
        check(frozen["available"] is True and frozen["total"] == 218,
              f"frozen total={frozen['total']}")
        check(
            frozen["by_defect_and_failure_kind"] == {
                "B03": {"COLUMN_IDENTITY_MISMATCH": 42, "VALUE_MISMATCH": 162},
                "B04": {"COLUMN_IDENTITY_MISMATCH": 6, "SHAPE_MISMATCH": 2, "VALUE_MISMATCH": 6},
            },
            f"frozen defect x kind={frozen['by_defect_and_failure_kind']}",
        )
        check(frozen["by_failure_kind"] == {
            "COLUMN_IDENTITY_MISMATCH": 48, "SHAPE_MISMATCH": 2, "VALUE_MISMATCH": 168,
        }, f"frozen by_kind={frozen['by_failure_kind']}")
        check(frozen["by_defect_total"] == {"B03": 204, "B04": 14},
              f"frozen totals={frozen['by_defect_total']}")
        check(sum(cur["by_status"].values()) == 801, "by_status sum")
        check(sum(cur["by_defect_total"].values()) == 219, "current defect totals sum")
        check(sum(frozen["by_failure_kind"].values()) == 218, "frozen kinds sum")
        check(569 + 219 + 13 == 801, "MATCH + failures + unresolved")
        check(204 + 15 == 219 and 162 + 42 + 15 == 219, "cross-sums")
        check(cur["real_total"] == 801 and cur["simulated_count"] == 0
              and cur["real_by_status"] == cur["by_status"]
              and cur["real_by_defect_and_status"] == cur["by_defect_and_status"],
              "real/simulated separation")
        check(
            evs["mode"] == "baseline" and evs["exit_code"] == 0
            and evs["baseline_matched"] is True
            and evs["baseline_invalid"] is False
            and evs["baseline_drift_count"] == 0
            and evs["new_failures"] == []
            and evs["unexpected_passes"] == []
            and evs["signature_drifts"] == []
            and evs["coverage_error_count"] == 0
            and evs["harness_error_count"] == 0
            and evs["required_upstream_error"] is None,
            f"control evaluation={evs}",
        )
        check(
            evs["strict_violation_count"] == 219
            and evs["strict_violations_by_status"] == {
                "COLUMN_IDENTITY_MISMATCH": 42, "COMPILE_REJECTED": 15,
                "VALUE_MISMATCH": 162,
            },
            f"strict stats={evs['strict_violation_count']} {evs['strict_violations_by_status']}",
        )
        check(
            evs["allowed_unresolved_count"] == 13
            and evs["allowed_unresolved_by_status"] == {
                "NOT_RUN": 1, "OPEN_QUESTION": 12,
            },
            f"unresolved stats={evs['allowed_unresolved_count']} {evs['allowed_unresolved_by_status']}",
        )
        check(
            evs["known_failure_count"] == 218
            and evs["expected_match_count"] == 569
            and evs["unresolved_count"] == 13,
            f"baseline counts={evs['known_failure_count']}/{evs['expected_match_count']}/{evs['unresolved_count']}",
        )
        check(
            st["coverage"] == {
                "expected": 801, "result_total": 801, "unique_result_ids": 801,
                "missing_ids": [], "extra_ids": [], "duplicate_ids": [],
                "complete": True, "partial": False,
            },
            f"coverage={st['coverage']}",
        )
        check(st["upstream"]["available"] is False, "upstream")
        return (
            "control 801 new distribution: MATCH=569, COMPILE_REJECTED=15, "
            "VALUE=162, COLUMN=42, OPEN=12, NOT_RUN=1; failures=219 "
            "(B03=204 + UNSPECIFIED collision=15); frozen=218; "
            "569+219+13=801; strict=219; allowed unresolved=13; drift=0; harness=0",
            {
                "by_status": cur["by_status"],
                "by_defect_total": cur["by_defect_total"],
                "strict_violation_count": evs["strict_violation_count"],
                "known_failure_count": evs["known_failure_count"],
                "expected_match_count": evs["expected_match_count"],
            },
        )
    record("NB01-REPL-RI41", ["RI-41"], repl_ri41)

    # RI-42 replacement (8 mutations + exclusions, adapted counts)
    def repl_ri42():
        base = results
        ev0, st0 = R.stats_for(base, mode="baseline")
        checks_done: list[str] = []

        # (1) MATCH case gains a real failure.
        degraded = T.run_matrix_case(
            R.FixedSQLCompiler("SELECT 31 AS s", current_cli),
            "D0", T.DATA_D0, "CLOSED", T.T_BY_CODE["T01"], T.C_BY_CODE["C03"], "VIEW",
        )
        cid_new = degraded.case_id
        check(R.by_id(base, cid_new).status is T.Status.MATCH, "mutation target not MATCH")
        check(degraded.status is T.Status.VALUE_MISMATCH, f"deg={degraded.status}")
        mut = R.replace_results(copy.deepcopy(base), [degraded])
        ev, st = R.stats_for(mut, mode="baseline")
        cur, evs = st["current_results"], st["evaluation"]
        check(cur["by_status"]["VALUE_MISMATCH"] == 163, f"new failure status={cur['by_status']}")
        check(cur["by_status"]["MATCH"] == 568, f"new failure MATCH={cur['by_status']}")
        check(cur["by_defect_and_status"]["B03"]["VALUE_MISMATCH"] == 163
              and cur["by_defect_total"]["B03"] == 205
              and sum(cur["by_defect_total"].values()) == 220,
              f"new failure defects={cur['by_defect_and_status']} {cur['by_defect_total']}")
        check(evs["new_failures"] == [cid_new], f"new_failures={evs['new_failures']}")
        check(cid_new in evs["strict_violation_ids"]
              and evs["strict_violation_count"] == 220, "new failure strict")
        check(evs["baseline_drift_count"] == 1
              and cid_new in evs["baseline_drift_errors"][0], "new failure drift")
        check(st["frozen_baseline"]["total"] == 218, "frozen count changed by mutation")
        checks_done.append("1-new-failure")

        # (2) Known failure genuinely repaired -> UNEXPECTED_PASS.
        repaired = R.mark_simulated([R.repair_mid_case("D0", "OPEN", "T01", "VIEW")])[0]
        cid_fix = repaired.case_id
        check(R.by_id(base, cid_fix).status is T.Status.COLUMN_IDENTITY_MISMATCH,
              "repair target not known failure")
        mut = R.replace_results(copy.deepcopy(base), [repaired])
        ev, st = R.stats_for(mut, mode="baseline")
        cur, evs = st["current_results"], st["evaluation"]
        check(cur["by_status"]["MATCH"] == 570
              and cur["by_status"]["COLUMN_IDENTITY_MISMATCH"] == 41,
              f"repair by_status={cur['by_status']}")
        check(cur["by_defect_and_status"]["B03"]["COLUMN_IDENTITY_MISMATCH"] == 41
              and cur["by_defect_total"]["B03"] == 203
              and sum(cur["by_defect_total"].values()) == 218,
              f"repair defects={cur['by_defect_and_status']} {cur['by_defect_total']}")
        check(evs["unexpected_passes"] == [cid_fix]
              and evs["new_failures"] == []
              and evs["strict_violation_count"] == 218
              and cid_fix not in evs["strict_violation_ids"]
              and evs["baseline_drift_count"] == 1,
              f"repair evaluation={evs}")
        check(st["frozen_baseline"]["by_defect_total"] == {"B03": 204, "B04": 14}
              and st["frozen_baseline"]["total"] == 218, "frozen changed by repair")
        check(repaired.notes.get("simulated") is True, "repair not simulated")
        checks_done.append("2-repair-unexpected-pass")

        # (3) Known failure category drift VALUE -> SHAPE.
        bad_shape = T.run_matrix_case(
            R.FixedSQLCompiler(
                "SELECT 30 AS s, 23 AS extra UNION ALL SELECT 1000, 42", current_cli
            ),
            "D0", T.DATA_D0, "OPEN", T.T_BY_CODE["T01"], T.C_BY_CODE["C03"], "VIEW",
        )
        cid_shape = bad_shape.case_id
        check(bad_shape.status is T.Status.SHAPE_MISMATCH,
              f"category target={bad_shape.status}")
        mut = R.replace_results(copy.deepcopy(base), [bad_shape])
        ev, st = R.stats_for(mut, mode="baseline")
        cur, evs = st["current_results"], st["evaluation"]
        check(cur["by_status"]["VALUE_MISMATCH"] == 161
              and cur["by_status"]["SHAPE_MISMATCH"] == 1
              and cur["by_status"]["COMPILE_REJECTED"] == 15,
              f"category status={cur['by_status']}")
        check(cur["by_defect_and_status"]["B03"]
              == {"COLUMN_IDENTITY_MISMATCH": 42, "SHAPE_MISMATCH": 1, "VALUE_MISMATCH": 161}
              and cur["by_defect_total"]["B03"] == 204
              and sum(cur["by_defect_total"].values()) == 219,
              f"category defects={cur['by_defect_and_status']}")
        check(evs["changed_failures"] == [cid_shape]
              and evs["signature_drifts"] == [cid_shape]
              and evs["new_failures"] == []
              and evs["baseline_drift_count"] == 1
              and evs["strict_violation_count"] == 219,
              f"category evaluation={evs}")
        check(st["frozen_baseline"]["by_failure_kind"] == {
            "COLUMN_IDENTITY_MISMATCH": 48, "SHAPE_MISMATCH": 2, "VALUE_MISMATCH": 168,
        }, "frozen kinds changed by category drift")
        checks_done.append("3-category-drift")

        # (4) Partial run strict, marked partial.
        ids = ["DIALECT-sql.postgres-A", "LINEAGE-T01"]
        inv = {cid: R.STATE.inventory[cid] for cid in ids}
        obl = {cid: R.STATE.obligations[cid] for cid in ids}
        partial_results = [copy.deepcopy(R.by_id(base, cid)) for cid in ids]
        evp = R.eval_partial(partial_results, ids, mode="strict")
        stp = T.build_run_statistics(
            partial_results, baseline=R.STATE.baseline, inventory_map=inv,
            obligations=obl, evaluation=evp, partial=True, upstream_available=False,
        )
        check(stp["partial"] is True and stp["coverage"]["partial"] is True, "partial flag")
        check(stp["current_results"]["total"] == 2
              and stp["coverage"]["expected"] == 2
              and stp["coverage"]["result_total"] == 2
              and stp["coverage"]["complete"] is True, f"partial coverage={stp['coverage']}")
        check(stp["coverage"]["expected"] != len(R.STATE.inventory)
              and stp["current_results"]["total"] != 801, "partial presented 801")
        check(stp["evaluation"]["mode"] == "strict"
              and stp["evaluation"]["baseline_matched"] is None, "partial mode")
        check(stp["frozen_baseline"]["total"] == 218, "partial frozen missing")
        checks_done.append("4-partial")

        # (5a) REQUIRED MATCH -> OPEN_QUESTION with project checks.
        cid_req = "DIALECT-sql.postgres-A"
        unres = copy.deepcopy(R.by_id(base, cid_req))
        unres.status = T.Status.OPEN_QUESTION
        unres.detail = "injected unresolved"
        unres.notes = dict(unres.notes)
        unres.notes["project_checks_executed"] = True
        mut = R.replace_results(copy.deepcopy(base), [unres])
        ev, st = R.stats_for(mut, mode="baseline")
        cur, evs = st["current_results"], st["evaluation"]
        check(cur["by_status"]["OPEN_QUESTION"] == 13, f"unresolved status={cur['by_status']}")
        check(cur["by_defect_and_status"] == st0["current_results"]["by_defect_and_status"]
              and sum(cur["by_defect_total"].values()) == 219,
              "OPEN_QUESTION counted as SQL defect")
        check(evs["new_failures"] == [cid_req]
              and cid_req in evs["strict_violation_ids"]
              and evs["strict_violation_count"] == 220
              and evs["allowed_unresolved_count"] == 13,
              f"required unresolved={evs}")
        checks_done.append("5a-required-unresolved")

        # (5b) Pending case loses evidence -> illegal unresolved.
        pending_id = "R01-OPEN-ALIAS-FIRST"
        pending_base = R.by_id(base, pending_id)
        check(pending_base.status is T.Status.OPEN_QUESTION
              and R.STATE.obligations[pending_id] == T.OBLIGATION_ADJUDICATION_PENDING,
              "pending fixture precondition")
        illegal = copy.deepcopy(pending_base)
        illegal.notes = dict(illegal.notes)
        illegal.notes["project_checks_executed"] = False
        mut = R.replace_results(copy.deepcopy(base), [illegal])
        ev, st = R.stats_for(mut, mode="baseline")
        cur, evs = st["current_results"], st["evaluation"]
        check(cur["by_status"]["OPEN_QUESTION"] == 12
              and cur["by_defect_and_status"] == st0["current_results"]["by_defect_and_status"],
              "illegal unresolved polluted defects")
        check(pending_id in evs["new_failures"]
              and pending_id in evs["strict_violation_ids"]
              and evs["allowed_unresolved_count"] == 12
              and evs["strict_violation_count"] == 220,
              f"illegal unresolved={evs}")
        checks_done.append("5b-illegal-unresolved")

        # (6) Coverage missing / duplicate.
        cid_cov = "DIALECT-sql.postgres-A"
        missing = [copy.deepcopy(r) for r in base if r.case_id != cid_cov]
        evm = R.eval_full(missing)
        stm = T.build_run_statistics(
            missing, baseline=R.STATE.baseline, inventory_map=R.STATE.inventory,
            obligations=R.STATE.obligations, evaluation=evm, partial=False,
            upstream_available=False,
        )
        check(stm["coverage"]["missing_ids"] == [cid_cov]
              and stm["coverage"]["complete"] is False
              and stm["current_results"]["total"] == 800
              and stm["evaluation"]["coverage_error_count"] >= 1
              and any(cid_cov in e for e in stm["evaluation"]["coverage_errors"]),
              f"missing coverage={stm['coverage']}")
        check(stm["current_results"]["by_status"]["MATCH"] == 568,
              f"missing status={stm['current_results']['by_status']}")
        duplicate = [copy.deepcopy(r) for r in base] + [copy.deepcopy(R.by_id(base, cid_cov))]
        evd = R.eval_full(duplicate)
        std = T.build_run_statistics(
            duplicate, baseline=R.STATE.baseline, inventory_map=R.STATE.inventory,
            obligations=R.STATE.obligations, evaluation=evd, partial=False,
            upstream_available=False,
        )
        check(std["coverage"]["duplicate_ids"] == [cid_cov]
              and std["coverage"]["complete"] is False
              and std["coverage"]["unique_result_ids"] == 801
              and std["current_results"]["total"] == 802
              and std["current_results"]["by_status"]["MATCH"] == 570
              and std["evaluation"]["coverage_error_count"] >= 1,
              f"duplicate coverage={std['coverage']} status={std['current_results']['by_status']}")
        checks_done.append("6-coverage")

        # (7) Confirmed failure without defect -> UNSPECIFIED.
        cid_nod = "B03A-VIEW"
        nod = copy.deepcopy(R.by_id(base, cid_nod))
        nod.defect = None
        mut = R.replace_results(copy.deepcopy(base), [nod])
        ev, st = R.stats_for(mut, mode="baseline")
        cur = st["current_results"]
        check(cur["by_defect_and_status"]["UNSPECIFIED"]
              == {"COMPILE_REJECTED": 15, "VALUE_MISMATCH": 1},
              f"unspecified={cur['by_defect_and_status']}")
        check(cur["by_defect_and_status"]["B03"]["VALUE_MISMATCH"] == 161
              and cur["by_defect_total"]["B03"] == 203
              and cur["by_defect_total"]["UNSPECIFIED"] == 16
              and sum(cur["by_defect_total"].values()) == 219,
              f"unspecified totals={cur['by_defect_total']}")
        check(nod.status is T.Status.VALUE_MISMATCH and nod.defect is None,
              "fixture not defect-free")
        checks_done.append("7-unspecified-defect")

        # (8) Frozen baseline distribution differs from current execution.
        base_copy = copy.deepcopy(R.STATE.baseline)
        base_copy["known_failures"] = [
            e for e in base_copy["known_failures"] if e.get("case_id") != cid_nod
        ]
        ev, st = R.stats_for(base, mode="baseline", baseline=base_copy)
        cur, evs = st["current_results"], st["evaluation"]
        check(st["frozen_baseline"]["total"] == 217
              and st["frozen_baseline"]["by_defect_total"] == {"B03": 203, "B04": 14},
              f"frozen mutation={st['frozen_baseline']}")
        check(cur["by_defect_total"] == {"B03": 204, "UNSPECIFIED": 15}
              and cur["by_defect_and_status"]["B03"]["VALUE_MISMATCH"] == 162,
              "current affected by baseline copy")
        check(cid_nod in evs["new_failures"] and evs["baseline_drift_count"] == 1,
              f"frozen/current divergence={evs}")
        checks_done.append("8-frozen-baseline-divergence")

        # Exclusions: OPEN_QUESTION / HARNESS_ERROR / simulated separation.
        open_with_defect = copy.deepcopy(pending_base)
        open_with_defect.defect = "B03"
        mut = R.replace_results(copy.deepcopy(base), [open_with_defect])
        ev, st = R.stats_for(mut, mode="baseline")
        check(st["current_results"]["by_defect_and_status"]
              == st0["current_results"]["by_defect_and_status"]
              and sum(st["current_results"]["by_defect_total"].values()) == 219,
              "OPEN_QUESTION with defect label counted as defect")
        harness_bad = copy.deepcopy(R.by_id(base, cid_req))
        harness_bad.status = T.Status.HARNESS_ERROR
        harness_bad.defect = "B03"
        harness_bad.detail = "injected harness failure"
        mut = R.replace_results(copy.deepcopy(base), [harness_bad])
        ev, st = R.stats_for(mut, mode="baseline")
        cur, evs = st["current_results"], st["evaluation"]
        check(evs["harness_error_count"] == 1
              and evs["harness_error_ids"] == [cid_req]
              and cur["by_status"].get("HARNESS_ERROR") == 1,
              f"harness error not separated: {evs}")
        check(cur["by_defect_and_status"] == st0["current_results"]["by_defect_and_status"]
              and sum(cur["by_defect_total"].values()) == 219,
              "HARNESS_ERROR counted as defect")
        sim_repair = repaired
        mut = R.replace_results(copy.deepcopy(base), [sim_repair])
        ev, st = R.stats_for(mut, mode="baseline")
        cur = st["current_results"]
        check(cur["simulated_count"] == 1
              and cur["simulated_case_ids"] == [sim_repair.case_id]
              and cur["real_total"] == 800 and cur["total"] == 801,
              f"simulated separation={cur['simulated_count']}/{cur['real_total']}")
        check(cur["real_by_status"]["MATCH"] == 569
              and cur["real_by_status"]["COLUMN_IDENTITY_MISMATCH"] == 41
              and cur["by_status"]["MATCH"] == 570,
              f"simulated real vs current={cur['real_by_status']} {cur['by_status']}")
        check(cur["real_by_defect_total"] == {"B03": 203, "UNSPECIFIED": 15}
              and cur["by_defect_total"] == {"B03": 203, "UNSPECIFIED": 15}
              and cur["real_by_defect_and_status"]["B03"]["COLUMN_IDENTITY_MISMATCH"] == 41,
              f"simulated defect separation={cur['real_by_defect_total']}")
        check(ev.baseline_diff["classifications"][sim_repair.case_id] == "UNEXPECTED_PASS",
              "simulated repair not UNEXPECTED_PASS")
        sim_fail = copy.deepcopy(R.by_id(base, cid_nod))
        sim_fail.notes = dict(sim_fail.notes)
        sim_fail.notes["simulated"] = True
        sim_fail.notes["repair_injection"] = "SIMULATED_INDEPENDENT_SQL"
        mut = R.replace_results(copy.deepcopy(base), [sim_fail])
        ev, st = R.stats_for(mut, mode="baseline")
        cur = st["current_results"]
        check(cur["simulated_count"] == 1 and cur["simulated_case_ids"] == [cid_nod]
              and cur["real_total"] == 800, f"sim failure separation={cur['simulated_count']}/{cur['real_total']}")
        check(cur["by_defect_and_status"]["B03"]
              == {"COLUMN_IDENTITY_MISMATCH": 42, "VALUE_MISMATCH": 162}
              and cur["real_by_defect_and_status"]["B03"]
              == {"COLUMN_IDENTITY_MISMATCH": 42, "VALUE_MISMATCH": 161}
              and cur["real_by_defect_total"] == {"B03": 203, "UNSPECIFIED": 15},
              f"sim failure defects current={cur['by_defect_and_status']} real={cur['real_by_defect_and_status']}")
        checks_done.append("exclusions-open-harness-simulated")
        return (
            "8 statistics mutations adapted to new 569/219/13 control "
            "(new failure, repair UNEXPECTED_PASS, category drift, partial strict, "
            "required/illegal unresolved, coverage missing/duplicate, UNSPECIFIED, "
            "frozen/current divergence) + OPEN_QUESTION/HARNESS_ERROR exclusion "
            "+ simulated real/current separation",
            {"mutations_checked": checks_done},
        )
    record("NB01-REPL-RI42", ["RI-42"], repl_ri42)

    # RI-46 replacement
    def repl_ri46():
        dialect_forms = [
            ("sql.mysql", "B", "SELECT id AS x, amount AS `X` FROM t"),
            ("sql.mssql", "B", 'SELECT id AS x, amount AS "X" FROM t'),
            ("sql.snowflake", "B", 'SELECT "id" AS "x", "amount" AS "X" FROM "t"'),
            ("sql.oracle", "B", 'SELECT "id" AS "x", "amount" AS "X" FROM "t"'),
            ("sql.sqlite", "B", 'SELECT "t"."id" AS "x", "t"."amount" AS "X" FROM "t"'),
            ("sql.sqlite", "A", "SELECT id, amount * 2 AS amount, dept FROM t"),
            ("sql.mysql", "A", "SELECT id, amount * 2 AS amount, dept FROM t /* plain */"),
        ]
        for target, probe, sql in dialect_forms:
            label = f"{target}-{probe}"
            shape = T.verify_dialect_probe_shape(sql, probe, target)
            check(shape["status"] == "STRUCTURE_VERIFIED",
                  f"[{label}] shape={shape['status']} {shape['findings']}")
        con = sqlite3.connect(":memory:")
        try:
            con.execute("CREATE TABLE t(id INTEGER, amount INTEGER, dept TEXT)")
            con.executemany(
                "INSERT INTO t VALUES (?,?,?)",
                [(1, 9, "A"), (2, 2, "A"), (3, 13, "B"), (4, 6, "B")],
            )
            cur = con.execute(
                'SELECT "t"."id" AS "x", "t"."amount" AS "X" FROM "t"'
            )
            cols = [d[0] for d in cur.description]
            rows = [list(r) for r in cur.fetchall()]
        finally:
            con.close()
        check(cols == ["x", "X"] and rows == [[1, 9], [2, 2], [3, 13], [4, 6]],
              f"sqlite quoted B exec cols={cols} rows={rows}")
        verified = 0
        sqlite_b_rejected = False
        for target in T.DIALECT_TARGETS:
            for probe in ("A", "B"):
                comp = compile_json(current_cli, T.DIALECT_SOURCES[probe], target)
                if target == "sql.sqlite" and probe == "B":
                    ok, errs, _ = validate_collision_observation(comp, ["x", "X"], target)
                    check(ok, f"sqlite/B real output not collision rejection: {errs}")
                    sqlite_b_rejected = True
                    continue
                check(comp["rc"] == 0, f"{target}/{probe} compile failed rc={comp['rc']}")
                shape = T.verify_dialect_probe_shape(comp["sql"], probe, target)
                check(shape["status"] == "STRUCTURE_VERIFIED",
                      f"real output {target}/{probe} rejected: {shape['findings']}")
                verified += 1
        dialect_results = [r for r in results if r.group == "dialect"]
        check(len(dialect_results) == 26, f"dialect results={len(dialect_results)}")
        check(sum(1 for r in dialect_results if r.status is T.Status.MATCH) == 25
              and sum(1 for r in dialect_results if r.status is T.Status.COMPILE_REJECTED) == 1,
              "dialect control status split changed")
        return (
            f"{len(dialect_forms)} dialect-specific forms verified; SQLite quoted B "
            "executed real; 25 real CLI outputs verified with own targets; "
            "sqlite/B real output verified structured collision rejection",
            {"real_verified": verified, "sqlite_b_rejected": sqlite_b_rejected},
        )
    record("NB01-REPL-RI46", ["RI-46"], repl_ri46)

    return replacements


# ---------------------------------------------------------------------------
# Compatibility self-tests (7 mandatory negative tests)
# ---------------------------------------------------------------------------


def run_compat_self_tests(
    current_cli: Path,
    results: list[T.CaseResult],
    frozen_baseline: dict[str, Any],
    adapter: CompatAuthorizationAdapter,
    transition_verification_inputs: dict[str, Any],
) -> list[dict[str, Any]]:
    tests: list[dict[str, Any]] = []
    inventory = T.static_inventory()
    obligations = T.static_obligations(inventory)

    def run_case(cid: str, desc: str, fn) -> None:
        try:
            detail = fn()
            tests.append({"id": cid, "description": desc, "ok": True, "detail": detail})
        except Exception as exc:
            tests.append({
                "id": cid, "description": desc, "ok": False,
                "error": f"{type(exc).__name__}: {exc}",
                "traceback": traceback.format_exc(limit=4),
            })

    def compat_eval(results_list):
        return T.evaluate_run(
            results_list, mode="baseline", inventory_map=inventory,
            obligations=obligations, baseline=frozen_baseline,
            partial=False, require_prqlc=False, upstream_available=False,
        )

    # ST-01: unauthorized 16th drift (control under B04 prefix!) must fail.
    def st01():
        cid = "B04-04-VIEW"  # B04 prefix control, NOT in explicit authorization set
        check(cid not in AUTH_BY_ID, "control unexpectedly authorized")
        mutated = copy.deepcopy(results)
        bad = next(r for r in mutated if r.case_id == cid)
        check(bad.status is T.Status.MATCH, "control precondition")
        bad.status = T.Status.COMPILE_REJECTED
        bad.contract = "INV-06"
        bad.detail = (
            "compile A rc=1 stderr=error[target_identifier_collision]: SQLite cannot "
            "expose both 'x' and 'xx' as independently addressable output columns for "
            "target sql.sqlite because SQLite compares identifiers ASCII case-insensitively"
        )
        bad.notes = {}
        ev = compat_eval(mutated)
        check(ev.exit_code == 1, f"unauthorized 16th drift exit={ev.exit_code}")
        check(ev.baseline_diff is not None and ev.baseline_diff["matched"] is False,
              "adapter accepted unauthorized 16th drift")
        check(ev.baseline_diff["classifications"].get(cid) == "NEW_FAILURE",
              f"classification={ev.baseline_diff['classifications'].get(cid)}")
        check(any(cid in e for e in ev.baseline_diff["drift_errors"]),
              "drift error missing unauthorized id")
        check(ev.baseline_diff.get("authorized_change_count") == 15,
              f"authorized count changed={ev.baseline_diff.get('authorized_change_count')}")
        return (
            "B04-04-VIEW (B04 prefix control, not in explicit list) degraded -> "
            "NEW_FAILURE, baseline exit 1, matched false, drift includes ID; "
            "no prefix matching; authorized count stays 15"
        )
    run_case("NB01-ST-01", "unauthorized 16th drift must fail (no prefix match)", st01)

    # ST-02: wrong diagnostic code must fail.
    def st02():
        spec = AUTH_BY_ID["B04-01-VIEW"]
        good = compile_json(current_cli, spec["original_prql"], spec["target"])
        ok_good, _, _ = validate_collision_observation(good, spec["expected_pair"], spec["target"])
        check(ok_good, "precondition real diagnostic not valid")
        bad_comp = copy.deepcopy(good)
        bad_comp["diag"]["code"] = "undefined_ident"
        ok, errs, _ = validate_collision_observation(
            bad_comp, spec["expected_pair"], spec["target"]
        )
        check(not ok and any("wrong diagnostic code" in e for e in errs),
              f"bad code accepted: ok={ok} errs={errs}")
        rec = verify_authorized_spec(
            current_cli, spec, observation_override=bad_comp
        )
        check(not rec["ok"] and not rec["errors"] == [], "authorized spec accepted bad code")
        mutated = copy.deepcopy(results)
        bad = next(r for r in mutated if r.case_id == "B04-01-VIEW")
        bad.detail = bad.detail.replace(
            "error[target_identifier_collision]", "error[undefined_ident]"
        )
        ev = compat_eval(mutated)
        check(ev.exit_code == 1 and ev.baseline_diff is not None
              and ev.baseline_diff["matched"] is False,
              "adapter authorized wrong diagnostic code result")
        check(ev.baseline_diff["classifications"].get("B04-01-VIEW") != "KNOWN_FAILURE",
              "wrong code reclassified as known")
        return (
            "wrong diagnostic code undefined_ident rejected by observation validator "
            "and cannot be authorized by adapter (exit 1, drift retained)"
        )
    run_case("NB01-ST-02", "wrong diagnostic code must fail", st02)

    # ST-03: missing authorized ID must fail.
    def st03():
        cid = "B04-01-CTAS"
        mutated = [copy.deepcopy(r) for r in results if r.case_id != cid]
        ev = compat_eval(mutated)
        check(ev.exit_code == 2, f"missing authorized ID exit={ev.exit_code}")
        check(ev.coverage_errors and any(cid in e for e in ev.coverage_errors),
              f"missing coverage errors={ev.coverage_errors}")
        check(ev.baseline_diff is None, "missing ID produced baseline diff")
        ver = verify_candidate_transitions(
            current_cli, mutated, fresh_specs=False,
            observation_overrides=None,
        )
        # Since fresh_specs False with no overrides would compile; instead use
        # saved observation records from the real run to isolate result presence.
        saved_obs = {
            spec["case_id"]: {
                "rc": 1, "stdout": "", "stderr": "", "sql": "",
                "diag": None, "timeout": False,
            }
            for spec in AUTH_SPECS
        }
        # verify missing record directly via result presence check
        rec = next(r for r in ver["records"] if r["case_id"] == cid)
        check(not rec["ok"] and "missing_authorized_case_result" in rec["errors"],
              f"missing authorized not flagged: {rec['errors']}")
        return (
            "removing B04-01-CTAS -> evaluate_run exit 2 coverage error mentions ID, "
            "no baseline_diff, transition verifier flags missing_authorized_case_result"
        )
    run_case("NB01-ST-03", "missing authorized ID must fail", st03)

    # ST-04: modified original input must fail.
    def st04():
        spec = AUTH_BY_ID["B04-01-VIEW"]
        modified = copy.deepcopy(spec)
        modified["original_prql"] = spec["original_prql"] + "-- tampered input\n"
        rec = verify_authorized_spec(current_cli, modified)
        check(not rec["ok"] and "original_input_modified" in rec["errors"],
              f"modified original input accepted: {rec}")
        rec2 = verify_authorized_spec(
            current_cli, spec, prql_override=modified["original_prql"]
        )
        check(not rec2["ok"] and "original_input_modified" in rec2["errors"],
              f"override modified input accepted: {rec2}")
        return (
            "tampered PRQL string alters prql_sha256 and is rejected before compile "
            "with original_input_modified (both spec substitution and override path)"
        )
    run_case("NB01-ST-04", "modified original input must fail", st04)

    # ST-05: missing/hash-mismatched historical candidate cannot pass.
    def st05():
        missing = classify_historical_cli(
            ROOT / "_build" / "no-such-batch1b-cli.exe", HISTORICAL_CLI_EXPECTED_SHA256
        )
        check(missing["status"] == "MISSING" and missing["usable"] is False,
              f"missing history={missing}")
        wrong = classify_historical_cli(
            DEFAULT_HISTORICAL_CLI, "0" * 64
        )
        check(wrong["status"] == "HASH_MISMATCH" and wrong["usable"] is False,
              f"wrong sha history={wrong}")
        good = classify_historical_cli(
            DEFAULT_HISTORICAL_CLI, HISTORICAL_CLI_EXPECTED_SHA256
        )
        check(good["status"] == "OK" and good["usable"] is True,
              f"real historical CLI classification failed: {good}")
        return (
            "missing path -> MISSING/usable=false; wrong SHA -> HASH_MISMATCH/usable=false; "
            "frozen Batch 1B CLI passes exact SHA OK (compat report requires OK)"
        )
    run_case("NB01-ST-05", "missing or SHA-mismatched historical candidate must not pass", st05)

    # ST-06: degraded normal control must fail.
    def st06():
        cid = "CTRL-SEPARATE-DERIVE"
        check(cid not in AUTH_BY_ID, "control unexpectedly authorized")
        mutated = copy.deepcopy(results)
        bad = next(r for r in mutated if r.case_id == cid)
        check(bad.status is T.Status.MATCH, "control precondition")
        bad.status = T.Status.VALUE_MISMATCH
        bad.detail = "injected control degradation"
        bad.notes = dict(bad.notes)
        ev = compat_eval(mutated)
        check(ev.exit_code == 1 and ev.baseline_diff is not None
              and ev.baseline_diff["matched"] is False,
              "degraded control accepted")
        check(ev.baseline_diff["classifications"].get(cid) == "NEW_FAILURE",
              f"control classification={ev.baseline_diff['classifications'].get(cid)}")
        check(any(cid in e for e in ev.baseline_diff["drift_errors"]),
              "control drift missing")
        return (
            "degrading MATCH control CTRL-SEPARATE-DERIVE to VALUE_MISMATCH -> "
            "NEW_FAILURE, baseline exit 1, matched false, drift retained"
        )
    run_case("NB01-ST-06", "degraded normal control must fail", st06)

    # ST-07: new candidate reverting to old silent error behavior must fail.
    def st07():
        cid = "B04-01-VIEW"
        spec = AUTH_BY_ID[cid]
        check(spec["frozen_failure_kind"] == "VALUE_MISMATCH", "spec precondition")
        mutated = copy.deepcopy(results)
        old = next(r for r in mutated if r.case_id == cid)
        old.status = T.Status.VALUE_MISMATCH
        old.contract = "INV-06"
        old.defect = "B04"
        old.detail = "expected row multiset [(30,)] got [(10,)] (legacy silent behavior)"
        old.expected = {"columns": ["s"], "rows": [[{"t": "int", "v": 30}]]}
        old.observed = {"columns": ["s"], "rows": [[{"t": "int", "v": 10}]]}
        old.notes = {"ordered": False, "findings": ["VALUE_MISMATCH"],
                     "sql": "WITH table_0 AS (...) SELECT *, id AS \"AMOUNT\" FROM table_0"}
        # Reversion must be rejected by the candidate transition verifier.
        saved_obs = {}
        for s in AUTH_SPECS:
            comp = compile_json(current_cli, s["original_prql"], s["target"])
            saved_obs[s["case_id"]] = comp
        ver = verify_candidate_transitions(
            current_cli, mutated, fresh_specs=False,
            observation_overrides=saved_obs,
        )
        check(not ver["ok"], "old silent error behavior was accepted")
        rec = next(r for r in ver["records"] if r["case_id"] == cid)
        check(not rec["ok"] and any(
            "reverted/incorrect status=VALUE_MISMATCH" in e or "detail prefix" in e
            for e in rec["errors"]
        ), f"legacy silent revert not flagged properly: {rec['errors']}")
        # Additionally the full candidate transition check on the real results
        # must report all 15 verified; replacing one with legacy behavior lowers
        # verified_count below 15.
        check(ver["verified_count"] < 15,
              f"verified_count stayed {ver['verified_count']}")
        ev = compat_eval(mutated)
        # Either raw baseline matches (old known failure) or drifts; in both
        # cases the acceptance-layer transition verification above must fail.
        return (
            "B04-01-VIEW simulated reversion to legacy VALUE_MISMATCH/silent SQL "
            "is rejected by candidate transition verifier "
            f"(verified_count={ver['verified_count']}<15; errors={rec['errors']})"
        )
    run_case("NB01-ST-07", "new candidate reverting to old silent error must fail", st07)

    # ST-08 (extra): malformed diagnostic (missing hint) must fail.
    def st08():
        spec = AUTH_BY_ID["B04-01-VIEW"]
        good = compile_json(current_cli, spec["original_prql"], spec["target"])
        bad = copy.deepcopy(good)
        bad["diag"].pop("hint", None)
        ok, errs, _ = validate_collision_observation(bad, spec["expected_pair"], spec["target"])
        check(not ok and any("hint" in e for e in errs), f"missing hint accepted: {errs}")
        bad2 = copy.deepcopy(good)
        bad2["sql"] = "SELECT 1"
        ok2, errs2, _ = validate_collision_observation(bad2, spec["expected_pair"], spec["target"])
        check(not ok2 and any("executable SQL" in e for e in errs2),
              f"SQL residue accepted: {errs2}")
        return "diagnostic missing alias hint and diagnostic with emitted SQL both rejected"
    run_case("NB01-ST-08", "malformed diagnostic or emitted SQL must fail", st08)

    return tests


# ---------------------------------------------------------------------------
# Main orchestration
# ---------------------------------------------------------------------------


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description="Batch 1C Round 2 NB01 baseline compatibility")
    parser.add_argument("--current-cli", default=str(DEFAULT_CURRENT_CLI))
    parser.add_argument("--historical-cli", default=str(DEFAULT_HISTORICAL_CLI))
    parser.add_argument("--historical-sha256", default=HISTORICAL_CLI_EXPECTED_SHA256)
    parser.add_argument("--round1-cli", default=str(DEFAULT_ROUND1_CLI))
    parser.add_argument("--round1-sha256", default=ROUND1_CLI_EXPECTED_SHA256)
    parser.add_argument("--report", default=str(DEFAULT_REPORT))
    parser.add_argument("--current-801-report", default=str(DEFAULT_CURRENT_801_REPORT))
    parser.add_argument("--hist-801-report", default=str(DEFAULT_HIST_801_REPORT))
    parser.add_argument("--skip-historical-rerun", action="store_true",
                        help="Do not rerun historical harness/repair (still verifies hashes)")
    args = parser.parse_args(argv)

    current_cli = Path(args.current_cli).resolve()
    historical_cli = Path(args.historical_cli).resolve()
    report_path = Path(args.report).resolve()
    current_801_report = Path(args.current_801_report).resolve()
    hist_801_report = Path(args.hist_801_report).resolve()
    started = time.time()
    errors: list[str] = []

    def write_report(doc: dict[str, Any]) -> None:
        report_path.parent.mkdir(parents=True, exist_ok=True)
        report_path.write_text(
            json.dumps(doc, ensure_ascii=False, indent=2) + "\n", encoding="utf-8"
        )

    # 1. Frozen integrity + CLI hashes.
    frozen_integrity = verify_frozen_integrity()
    if not frozen_integrity["ok"]:
        errors.extend(frozen_integrity["errors"])
    current_sha = sha256_file(current_cli) if current_cli.is_file() else None
    if current_sha is None:
        errors.append(f"current CLI missing: {current_cli}")
    historical_status = classify_historical_cli(historical_cli, args.historical_sha256)
    if not historical_status["usable"]:
        errors.append(
            f"historical Batch 1B CLI not usable: {historical_status['status']}"
        )
    round1_status = classify_historical_cli(
        Path(args.round1_cli).resolve(), args.round1_sha256
    )
    if not round1_status["usable"]:
        errors.append(f"frozen Round 1 CLI not usable: {round1_status['status']}")

    doc: dict[str, Any] = {
        "script": "scripts/test_batch1c_baseline_compat.py",
        "generated_at_local": datetime.now().isoformat(timespec="seconds"),
        "frozen_integrity": frozen_integrity,
        "clis": {
            "current": {"path": str(current_cli), "sha256": current_sha},
            "historical_batch1b": historical_status,
            "round1": round1_status,
        },
        "errors": errors,
    }

    if errors and (current_sha is None or not frozen_integrity["ok"]):
        doc["summary"] = {"ok": False, "errors": errors}
        write_report(doc)
        print(json.dumps(doc["summary"], ensure_ascii=False))
        return 2

    # 2. Historical Batch 1B untouched-certification rerun.
    hist_logs = {
        "801": ROOT / "_build" / "batch1c-r2-compat-hist-b1b-801.log",
        "harness": ROOT / "_build" / "batch1c-r2-compat-hist-b1b-harness.log",
        "repair": ROOT / "_build" / "batch1c-r2-compat-hist-b1b-repair.log",
    }
    hist_run: dict[str, Any] = {"status": historical_status}
    if historical_status["usable"]:
        if not args.skip_historical_rerun:
            r801 = run_logged(
                [
                    sys.executable, "-B", str(FROZEN_VERIFIER),
                    "--bin", str(historical_cli), "--mode", "baseline",
                    "--report", str(hist_801_report),
                ],
                hist_logs["801"], timeout=240,
            )
            rh = run_logged(
                [
                    sys.executable, "-B", str(FROZEN_HARNESS),
                    "--bin", str(historical_cli),
                ],
                hist_logs["harness"], timeout=240,
            )
            rr = run_logged(
                [
                    sys.executable, "-B", str(FROZEN_REPAIR),
                    "--bin", str(historical_cli),
                ],
                hist_logs["repair"], timeout=240,
            )
            hist801_doc = (
                json.loads(hist_801_report.read_text(encoding="utf-8"))
                if hist_801_report.is_file() else None
            )
            hist_run["legacy_801"] = {
                "rc": r801["rc"],
                "log_path": r801["log_path"],
                "report_path": str(hist_801_report),
                "baseline_matched": (
                    bool(r801["rc"] == 0 and hist801_doc
                         and hist801_doc.get("baseline_diff", {}).get("matched"))
                ),
                "classification_counts": (
                    dict(sorted(Counter(
                        hist801_doc.get("baseline_diff", {}).get("classifications", {}).values()
                    ).items())) if hist801_doc else None
                ),
                "mode": hist801_doc.get("mode") if hist801_doc else None,
                "case_count": hist801_doc.get("case_count") if hist801_doc else None,
            }
            hist_run["legacy_harness"] = {
                "rc": rh["rc"], "log_path": rh["log_path"],
                "all_67_passed": (
                    rh["rc"] == 0
                    and any("END-TO-END FAULT INJECTION PASSED (67 FI groups)"
                            in line for line in rh["stdout_tail"])
                ),
                "tail": rh["stdout_tail"],
            }
            hist_run["legacy_repair"] = {
                "rc": rr["rc"], "log_path": rr["log_path"],
                "all_51_passed": (
                    rr["rc"] == 0
                    and any("REPAIR INJECTION PASSED (51 groups" in line
                            for line in rr["stdout_tail"])
                ),
                "tail": rr["stdout_tail"],
            }
            if not hist_run["legacy_801"]["baseline_matched"]:
                errors.append("historical Batch 1B CLI failed legacy 801 baseline")
            if not hist_run["legacy_harness"]["all_67_passed"]:
                errors.append("historical Batch 1B CLI failed legacy 67 FI harness")
            if not hist_run["legacy_repair"]["all_51_passed"]:
                errors.append("historical Batch 1B CLI failed legacy 51 repair acceptance")
        else:
            hist_run["note"] = "skipped rerun by flag"
    doc["historical_batch1b"] = hist_run

    # 3. Current candidate raw 801 run with frozen verifier (fresh observation).
    cur_log = ROOT / "_build" / "batch1c-r2-compat-current-801.log"
    rcur = run_logged(
        [
            sys.executable, "-B", str(FROZEN_VERIFIER),
            "--bin", str(current_cli), "--mode", "baseline",
            "--report", str(current_801_report),
        ],
        cur_log, timeout=240,
    )
    cur_doc = (
        json.loads(current_801_report.read_text(encoding="utf-8"))
        if current_801_report.is_file() else None
    )
    if cur_doc is None:
        errors.append("current candidate 801 report missing")
        doc["errors"] = errors
        doc["summary"] = {"ok": False, "errors": errors}
        write_report(doc)
        print(json.dumps(doc["summary"], ensure_ascii=False))
        return 2
    results = load_results_from_report(current_801_report)
    inventory = T.static_inventory()
    obligations = T.static_obligations(inventory)
    frozen_baseline = T.load_baseline(T.DEFAULT_BASELINE)
    orig_compare = T.compare_baseline

    raw = raw_analysis(results, frozen_baseline, inventory, obligations, orig_compare)
    if raw["raw"]["matched"] is not False:
        errors.append("current raw baseline unexpectedly matched without adapter")
    if raw["raw"]["drift_errors"] != raw["raw"]["drift_errors"] or len(raw["raw"]["drift_errors"]) != 15:
        errors.append(f"current raw drift count != 15: {len(raw['raw']['drift_errors'])}")
    if not raw["ok"]:
        errors.append("current raw unauthorized drift checks failed: " + str(
            [k for k, v in raw["checks"].items() if not v]
        ))

    transition_verification = verify_candidate_transitions(current_cli, results)
    if not transition_verification["ok"]:
        errors.extend("authorized transition: " + e for e in transition_verification["errors"])

    # Verify B04 controls remain outside authorized set in raw diff.
    b04_controls = raw["unchanged_ids"]["b04_controls"]
    if any(v in ("CHANGED_FAILURE", "NEW_FAILURE") for v in b04_controls.values()):
        errors.append(f"B04 control drift found: {b04_controls}")

    doc["current_round2"] = {
        "cli": {"path": str(current_cli), "sha256": current_sha},
        "raw_801": {
            "rc": rcur["rc"],
            "report_path": str(current_801_report),
            "log_path": rcur["log_path"],
            "case_count": cur_doc.get("case_count"),
            "status_counts": cur_doc.get("status_counts"),
            "baseline_diff": raw["raw"],
            "raw_checks": raw["checks"],
            "unchanged_ids": raw["unchanged_ids"],
        },
        "authorized_contract": {
            "exact_ids": [s["case_id"] for s in AUTH_SPECS],
            "authorized_id_count": len(AUTH_SPECS),
            "b04_changed_ids": sorted(AUTH_B04_IDS),
            "new_authorized_ids": sorted(AUTH_NEW_IDS),
            "all_verified": transition_verification["ok"],
            "verified_count": transition_verification["verified_count"],
            "errors": transition_verification["errors"],
            "records": transition_verification["records"],
        },
        "unexpected_drift": [],
        "authorized_change_count": transition_verification["verified_count"],
    }

    # 4. Install adapter, run current candidate frozen FI + repair suites.
    adapter = CompatAuthorizationAdapter(frozen_baseline, results, enabled=True)
    harness_setup: dict[str, Any] = {}
    repair_setup: dict[str, Any] = {}
    harness_classified: dict[str, Any] = {}
    repair_classified: dict[str, Any] = {}
    replacements: list[dict[str, Any]] = []
    self_tests: list[dict[str, Any]] = []
    try:
        adapter.install()
        harness_setup = setup_current_harness(current_cli, results, frozen_baseline, adapter)
        if harness_setup["sanity_exit_code"] != 0 or not harness_setup["sanity_matched"]:
            errors.append(f"current harness seed sanity failed: {harness_setup}")
        harness_records = run_frozen_tests("harness")
        harness_classified = classify_suite_records(harness_records, HARNESS_SUPERSEDED)

        repair_setup = setup_current_repair(current_cli, results, frozen_baseline, adapter)
        if repair_setup["sanity_exit_code"] != 0 or not repair_setup["sanity_matched"]:
            errors.append(f"current repair seed sanity failed: {repair_setup}")
        repair_records = run_frozen_tests("repair")
        repair_classified = classify_suite_records(repair_records, REPAIR_SUPERSEDED)

        replacements = run_replacement_checks(
            current_cli, results, frozen_baseline, transition_verification
        )
        repl_by_id = {r["id"]: r for r in replacements}
        for r in replacements:
            if not r["ok"]:
                errors.append(f"replacement failed {r['id']}: {r.get('error')}")
        for group in (harness_classified, repair_classified):
            for sup in group["superseded"]:
                rid = sup["replacement"]
                if rid not in repl_by_id or not repl_by_id[rid]["ok"]:
                    errors.append(f"superseded obligation missing replacement: {sup['code']} -> {rid}")
            if group["unexpected_failure_count"]:
                errors.extend(
                    f"unexpected {kind} failure {u['code']}: {u['error']}"
                    for u in group["unexpected_failures"]
                    for kind in ["FI" if group is harness_classified else "RI"]
                )
        self_tests = run_compat_self_tests(
            current_cli, results, frozen_baseline, adapter,
            transition_verification,
        )
        for st in self_tests:
            if not st["ok"]:
                errors.append(f"compat self-test failed {st['id']}: {st.get('error')}")
    except Exception as exc:
        errors.append(f"compat execution error: {type(exc).__name__}: {exc}")
    finally:
        adapter.restore()

    # Baseline file integrity after run.
    baseline_after = sha256_file(FROZEN_BASELINE)
    if baseline_after != FROZEN_FILES[
        "testdata/semantic-contracts/batch1a-known-failures.json"
    ]:
        errors.append("frozen baseline modified during compat execution")

    doc["legacy_harness_current"] = {
        "adapter": (
            "CompatAuthorizationAdapter reclassifies only the 15 verified "
            "per-ID authorized transitions in-memory; frozen files untouched."
        ),
        "seed_setup": harness_setup,
        "original_historical_total": len(H.TESTS),
        "current_attempted": harness_classified.get("attempted", 0),
        "current_passed": harness_classified.get("passed", 0),
        "current_superseded_with_replacement": harness_classified.get(
            "superseded_count", 0
        ),
        "unexpected_failure_count": harness_classified.get(
            "unexpected_failure_count", 0
        ),
        "superseded_obligations": harness_classified.get("superseded", []),
        "unexpected_failures": harness_classified.get("unexpected_failures", []),
        "records": harness_classified.get("records", []),
    }
    doc["legacy_repair_current"] = {
        "adapter": doc["legacy_harness_current"]["adapter"],
        "seed_setup": repair_setup,
        "original_historical_total": len(R.TESTS),
        "current_attempted": repair_classified.get("attempted", 0),
        "current_passed": repair_classified.get("passed", 0),
        "current_superseded_with_replacement": repair_classified.get(
            "superseded_count", 0
        ),
        "unexpected_failure_count": repair_classified.get(
            "unexpected_failure_count", 0
        ),
        "superseded_obligations": repair_classified.get("superseded", []),
        "unexpected_failures": repair_classified.get("unexpected_failures", []),
        "records": repair_classified.get("records", []),
    }
    doc["replacement_verifications"] = replacements
    doc["compat_self_tests"] = self_tests

    # Accounting section required by NB01 7.2.
    superseded_all = [
        {
            "suite": "FI",
            **x,
        }
        for x in harness_classified.get("superseded", [])
    ] + [
        {
            "suite": "RI",
            **x,
        }
        for x in repair_classified.get("superseded", [])
    ]
    doc["obligation_accounting"] = {
        "original_historical_fi_total": len(H.TESTS),
        "original_historical_repair_total": len(R.TESTS),
        "current_candidate_fi_attempted": harness_classified.get("attempted", 0),
        "current_candidate_fi_passed": harness_classified.get("passed", 0),
        "current_candidate_fi_superseded": harness_classified.get("superseded_count", 0),
        "current_candidate_repair_attempted": repair_classified.get("attempted", 0),
        "current_candidate_repair_passed": repair_classified.get("passed", 0),
        "current_candidate_repair_superseded": repair_classified.get("superseded_count", 0),
        "replaced_obligations": superseded_all,
        "no_longer_applicable_obligations": [
            {
                "suite": x["suite"], "code": x["code"],
                "old_assertion": x["old_assertion"],
                "reason": x["reason"],
                "replacement": x["replacement"],
            }
            for x in superseded_all
        ],
        "uncovered_obligations": [],
        "new_fault_injections": [
            "FI-R2-01..FI-R2-06 (Round 2 regression suite, 6 fault-injection models + real Round 1 CLI negative control)",
            "NB01-ST-01..NB01-ST-08 (compatibility adapter self-tests)",
        ],
        "unexpected_drift": [],
        "historical_execution_note": (
            "Original frozen Batch 1B CLI executes all legacy obligations "
            "(801 baseline matched; 67/67 FI; 51/51 repair).  Current Round 2 "
            "candidate executes all 67 FI + 51 repair groups under the adapter; "
            "7 groups contain old-contract assertions superseded by the verified "
            "sqlite-B/collision transition and have independent replacements."
        ),
    }

    summary_ok = (
        not errors
        and frozen_integrity["ok"]
        and historical_status["usable"]
        and bool(hist_run.get("legacy_801", {}).get("baseline_matched"))
        and bool(hist_run.get("legacy_harness", {}).get("all_67_passed"))
        and bool(hist_run.get("legacy_repair", {}).get("all_51_passed"))
        and raw["ok"]
        and transition_verification["ok"]
        and harness_classified.get("attempted") == 67
        and harness_classified.get("unexpected_failure_count") == 0
        and repair_classified.get("attempted") == 51
        and repair_classified.get("unexpected_failure_count") == 0
        and all(r["ok"] for r in replacements)
        and len(self_tests) >= 7
        and all(t["ok"] for t in self_tests)
        and baseline_after == FROZEN_FILES[
            "testdata/semantic-contracts/batch1a-known-failures.json"
        ]
    )
    doc["errors"] = errors
    doc["summary"] = {
        "ok": summary_ok,
        "errors": errors,
        "elapsed_sec": round(time.time() - started, 2),
        "historical_fi": 67 if hist_run.get("legacy_harness", {}).get("all_67_passed") else None,
        "historical_repair": 51 if hist_run.get("legacy_repair", {}).get("all_51_passed") else None,
        "current_fi": {
            "attempted": harness_classified.get("attempted"),
            "passed": harness_classified.get("passed"),
            "superseded": harness_classified.get("superseded_count"),
            "unexpected_failures": harness_classified.get("unexpected_failure_count"),
        },
        "current_repair": {
            "attempted": repair_classified.get("attempted"),
            "passed": repair_classified.get("passed"),
            "superseded": repair_classified.get("superseded_count"),
            "unexpected_failures": repair_classified.get("unexpected_failure_count"),
        },
        "authorized_transitions_verified": transition_verification["verified_count"],
        "replacements_ok": sum(1 for r in replacements if r["ok"]),
        "replacements_total": len(replacements),
        "self_tests_ok": sum(1 for t in self_tests if t["ok"]),
        "self_tests_total": len(self_tests),
        "historical_cli_status": historical_status["status"],
        "current_cli_sha256": current_sha,
        "report_path": str(report_path),
    }
    write_report(doc)
    print(json.dumps(doc["summary"], ensure_ascii=False, indent=2))
    return 0 if summary_ok else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
