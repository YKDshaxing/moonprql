#!/usr/bin/env python3
"""Batch 1D Round 2 - NB02 obligation mapping for frozen Batch 1A suites.

Re-executes the frozen 67-group contract harness (test_semantic_contract_harness)
and 51-group repair acceptance (test_semantic_repair_acceptance) per group ID
against:
  * the frozen historical Batch 1B candidate (legacy seed distribution), and
  * the Batch 1D Round 2 candidate with an in-memory authorization adapter that
    reclassifies exactly the 155 verified Batch 1D drift transitions.

It never modifies frozen scripts/baselines/reports, never calls any script's
file-writing entrypoint, and writes only its own ``batch1d-r2-*`` report.
"""

from __future__ import annotations

import argparse
import copy
import json
import re
import sys
import time
from collections import Counter
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT / "scripts"))

import test_batch1c_baseline_compat as C1C  # noqa: E402
import test_semantic_contract_harness as H  # noqa: E402
import test_semantic_repair_acceptance as R  # noqa: E402
import test_sqlite_column_identity as T  # noqa: E402

HIST_CLI_DEFAULT = ROOT / "_build" / "cli-batch1b-final" / "moonprql.exe"
HIST_CLI_SHA = "e401e6fcf5cc923c1e6162e51f7f357a74046041300f453c933fe37b2711f064"
CUR_CLI_DEFAULT = ROOT / "_build" / "cli-batch1d-r2" / "moonprql.exe"
CUR_B1A_DEFAULT = ROOT / "_build" / "batch1d-r2-b1a-baseline.json"
HIST_B1A_DEFAULT = ROOT / "_build" / "batch1c-r2-compat-hist-b1b-801.json"
LEGACY_B1D_B1C_DEFAULT = ROOT / "_build" / "batch1d-b1c-baseline-compat.json"
STALE_CANDIDATE_SHA = "dd67d15f4f16e95847957d813d280ab360483b39e94fa4f63f17aae5744d1775"
OUT_DEFAULT = ROOT / "_build" / "batch1d-r2-obligations.json"
PROTECTED_NAMES = {
    "batch1d-b1c-baseline-compat.json",
    "batch1d-baseline-compat.json",
    "batch1d-b1a-baseline.json",
    "batch1d-open-identity-report.json",
}


def sha256_file(path: Path) -> str:
    import hashlib

    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest().lower()


def load_results_from_report(doc: dict[str, Any]) -> list[T.CaseResult]:
    out: list[T.CaseResult] = []
    for r in doc["results"]:
        out.append(T.CaseResult(
            case_id=r["case_id"], group=r["group"], status=T.Status(r["status"]),
            contract=r["contract"], defect=r["defect"], detail=r["detail"],
            expected=r["expected"], observed=r["observed"], notes=r["notes"],
        ))
    return out


def canon(value: Any) -> str:
    return json.dumps(value, sort_keys=True, ensure_ascii=False, separators=(",", ":"))


def expected_b03_field(case_id: str) -> str:
    return "r" if case_id.startswith("B03B-") else "amount"


def build_authorized_drift(
    frozen_baseline: dict[str, Any],
    b1a_doc: dict[str, Any],
) -> tuple[set[str], dict[str, dict[str, Any]], list[str]]:
    """Independently derive/verify the 155 authorized Batch 1D transitions."""
    errors: list[str] = []
    baseline_entries = {
        e["case_id"]: e for e in frozen_baseline.get("known_failures", [])
        if isinstance(e, dict) and isinstance(e.get("case_id"), str)
    }
    classifications = (b1a_doc.get("baseline_diff") or {}).get("classifications") or {}
    result_map = {r["case_id"]: r for r in b1a_doc.get("results", [])}
    drift_ids = {cid for cid, c in classifications.items() if c in ("CHANGED_FAILURE", "NEW_FAILURE")}
    specs: dict[str, dict[str, Any]] = {}
    for cid in sorted(drift_ids):
        res = result_map.get(cid)
        if not isinstance(res, dict):
            errors.append(f"{cid}: missing result record")
            continue
        cls = classifications[cid]
        baseline_entry = baseline_entries.get(cid)
        detail = str(res.get("detail") or "")
        if res.get("status") != "COMPILE_REJECTED":
            errors.append(f"{cid}: drift status={res.get('status')!r} not COMPILE_REJECTED")
            continue
        if cls == "CHANGED_FAILURE":
            if baseline_entry is None:
                errors.append(f"{cid}: CHANGED_FAILURE has no frozen baseline entry")
                continue
            defect = baseline_entry.get("defect")
            if defect == "B03":
                field = expected_b03_field(cid)
                if not (
                    "error[schema_required_for_overwrite]" in detail
                    and f"field '{field}'" in detail
                    and "target sql.sqlite" in detail
                    and "cannot safely overwrite" in detail
                ):
                    errors.append(f"{cid}: B03 diagnostic detail mismatch")
                    continue
                transition = "known_value_mismatch_to_schema_required_diagnostic"
            elif defect == "B04":
                pair = ("amount", "AMOUNT") if cid.startswith("B04-03-") else (
                    ("X", "x") if cid.startswith("B04-02-") else ("x", "X")
                )
                if not (
                    "error[target_identifier_collision]" in detail
                    and all(f"'{n}'" in detail for n in pair)
                    and "target sql.sqlite" in detail
                ):
                    errors.append(f"{cid}: B04 collision detail mismatch")
                    continue
                transition = "known_column_identity_failure_to_collision_diagnostic"
            else:
                errors.append(f"{cid}: unexpected CHANGED_FAILURE defect={defect!r}")
                continue
            specs[cid] = {
                "legacy_classification": "CHANGED_FAILURE",
                "compat_classification": "KNOWN_FAILURE",
                "transition": transition,
                "defect": defect,
            }
        elif cls == "NEW_FAILURE":
            if baseline_entry is not None:
                errors.append(f"{cid}: NEW_FAILURE unexpectedly present in frozen baseline")
                continue
            if "error[schema_required_for_overwrite]" in detail and "target " in detail:
                transition = "expected_match_to_authorized_open_overwrite_diagnostic"
            elif "error[target_identifier_collision]" in detail and "target sql.sqlite" in detail:
                transition = "expected_match_to_authorized_sqlite_collision_diagnostic"
            else:
                errors.append(f"{cid}: NEW_FAILURE detail is not an authorized diagnostic")
                continue
            specs[cid] = {
                "legacy_classification": "NEW_FAILURE",
                "compat_classification": "AUTHORIZED_CHANGE",
                "transition": transition,
                "defect": None,
            }
    counts = Counter(s["transition"] for s in specs.values())
    if len(specs) != 155:
        errors.append(f"authorized transition total={len(specs)} expected=155")
    if not (
        counts["known_value_mismatch_to_schema_required_diagnostic"] == 123
        and counts["known_column_identity_failure_to_collision_diagnostic"] == 14
        and counts["expected_match_to_authorized_open_overwrite_diagnostic"] == 17
        and counts["expected_match_to_authorized_sqlite_collision_diagnostic"] == 1
    ):
        errors.append(f"authorized transition split unexpected: {dict(counts)}")
    return drift_ids, specs, errors


class Round2AuthorizationAdapter:
    """In-memory-only authorization wrapper for the 155 verified transitions."""

    def __init__(
        self,
        frozen_baseline: dict[str, Any],
        seed_results: list[T.CaseResult],
        specs: dict[str, dict[str, Any]],
    ) -> None:
        self.frozen_baseline = frozen_baseline
        self.specs = specs
        self.frozen_entries = {
            e["case_id"]: e for e in frozen_baseline.get("known_failures", [])
        }
        self.seed_canon = {r.case_id: canon(r.to_json()) for r in seed_results}
        self._orig_compare = T.compare_baseline
        self.authorized_call_count = 0
        self.install()

    def authorize(
        self,
        raw: dict[str, Any],
        results: list[T.CaseResult],
        baseline: dict[str, Any],
    ) -> dict[str, Any]:
        if raw.get("baseline_invalid"):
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
        for cid, spec in self.specs.items():
            res = by_id.get(cid)
            if res is None:
                continue
            if canon(res.to_json()) != self.seed_canon.get(cid):
                continue
            if spec["legacy_classification"] == "CHANGED_FAILURE":
                entry = self.frozen_entries.get(cid)
                if entry is None or canon(baseline_entries.get(cid)) != canon(entry):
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
            else:
                if cid in baseline_entries:
                    continue
                if cls.get(cid) != "NEW_FAILURE":
                    continue
                expected_err = f"NEW_FAILURE: {cid} also failed in frozen baseline"
                # Frozen raw message format for NEW_FAILURE drift entries.
                candidates = [
                    e for e in drift
                    if e.startswith(f"NEW_FAILURE: {cid}")
                    or e == expected_err
                ]
                if len(candidates) != 1:
                    continue
                drift.remove(candidates[0])
                cls[cid] = "AUTHORIZED_CHANGE"
            authorized.append({"case_id": cid, **spec})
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

    def restore(self) -> None:
        T.compare_baseline = self._orig_compare


def run_tests_in_memory(kind: str) -> list[dict[str, Any]]:
    records: list[dict[str, Any]] = []
    if kind == "harness":
        for code, title, fn in H.TESTS:
            started = time.time()
            try:
                detail = fn()
                records.append({
                    "code": code, "title": title, "status": "PASS",
                    "detail": str(detail)[:500], "error": None,
                    "elapsed_sec": round(time.time() - started, 3),
                })
            except Exception as exc:  # noqa: BLE001
                records.append({
                    "code": code, "title": title, "status": "FAIL",
                    "detail": None, "error": f"{type(exc).__name__}: {exc}",
                    "elapsed_sec": round(time.time() - started, 3),
                })
    else:
        for code, title, category, fn in R.TESTS:
            started = time.time()
            try:
                detail = fn()
                records.append({
                    "code": code, "title": title, "category": category,
                    "status": "PASS", "detail": str(detail)[:500], "error": None,
                    "elapsed_sec": round(time.time() - started, 3),
                })
            except Exception as exc:  # noqa: BLE001
                records.append({
                    "code": code, "title": title, "category": category,
                    "status": "FAIL", "detail": None,
                    "error": f"{type(exc).__name__}: {exc}",
                    "elapsed_sec": round(time.time() - started, 3),
                })
    return records


def seed_harness(cli: Path, results: list[T.CaseResult], baseline: dict[str, Any]) -> dict[str, Any]:
    inventory = T.static_inventory()
    obligations = T.static_obligations(inventory)
    H.CTX = H.Ctx(cli.resolve(), T.Compiler(cli.resolve()), inventory, obligations, baseline, results)
    ev = H.eval_full(results)
    return {
        "exit_code": ev.exit_code,
        "matched": bool(ev.baseline_diff and ev.baseline_diff.get("matched")),
        "authorized_change_count": (ev.baseline_diff or {}).get("authorized_change_count"),
        "drift_errors": len((ev.baseline_diff or {}).get("drift_errors", [])),
    }


def seed_repair(cli: Path, results: list[T.CaseResult], baseline: dict[str, Any]) -> dict[str, Any]:
    bin_path = cli.resolve()
    R.STATE.bin_path = bin_path
    R.STATE.baseline_sha = T.sha256_file(T.DEFAULT_BASELINE)
    R.STATE.inventory = T.static_inventory()
    R.STATE.obligations = T.static_obligations(R.STATE.inventory)
    R.STATE.baseline = baseline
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
        "exit_code": ev.exit_code,
        "matched": bool(ev.baseline_diff and ev.baseline_diff.get("matched")),
        "authorized_change_count": (ev.baseline_diff or {}).get("authorized_change_count"),
        "drift_errors": len((ev.baseline_diff or {}).get("drift_errors", [])),
        "open_matrix_count": len(R.STATE.open_matrix_results),
        "open_mid_count": len(R.STATE.open_mid_results),
        "b03_count": len(R.STATE.b03_results),
    }


def legacy_report_info(path: Path) -> dict[str, Any]:
    info: dict[str, Any] = {"path": str(path), "exists": path.is_file()}
    if path.is_file():
        try:
            doc = json.loads(path.read_text(encoding="utf-8"))
            sha = (
                ((doc.get("clis") or {}).get("current") or {}).get("sha256")
                or (doc.get("summary") or {}).get("current_cli_sha256")
            )
            info.update({
                "sha256": sha256_file(path),
                "recorded_candidate_sha256": sha,
                "stale_candidate": sha == STALE_CANDIDATE_SHA,
                "summary_ok": (doc.get("summary") or {}).get("ok"),
                "historical_evidence_only": True,
                "cannot_be_final_evidence": True,
                "note": (
                    "Stale Batch 1C compatibility report produced for candidate "
                    f"{STALE_CANDIDATE_SHA}; it is not the Batch 1D Round 1 final "
                    "candidate 89f9878f... and not the Round 2 candidate. Read-only "
                    "historical record; never used as final candidate evidence."
                ),
            })
        except Exception as exc:  # noqa: BLE001
            info["error"] = f"{type(exc).__name__}: {exc}"
    return info




# ---------------------------------------------------------------------------
# Per-ID replacement verifications for obligations changed by Batch 1D R2
# ---------------------------------------------------------------------------

REPLACEMENT_IDS = {
    "FI-01": "R2-REPL-FI01", "FI-10": "R2-REPL-FI10", "FI-15": "R2-REPL-FI15",
    "FI-18": "R2-REPL-FI18", "FI-20": "R2-REPL-FI20", "FI-22": "R2-REPL-FI22",
    "FI-24": "R2-REPL-FI24", "FI-26": "R2-REPL-FI26", "FI-56": "R2-REPL-FI56",
    "FI-58": "R2-REPL-FI58", "FI-65": "R2-REPL-FI65", "FI-66": "R2-REPL-FI66",
    "FI-67": "R2-REPL-FI67",
    "RI-14": "R2-REPL-RI14", "SCENARIO-B": "R2-REPL-SCENARIO-B",
    "RI-26": "R2-REPL-RI26", "RI-36": "R2-REPL-RI36", "RI-37": "R2-REPL-RI37",
    "RI-38": "R2-REPL-RI38", "RI-40": "R2-REPL-RI40", "RI-41": "R2-REPL-RI41",
    "RI-42": "R2-REPL-RI42", "RI-46": "R2-REPL-RI46", "RI-48": "R2-REPL-RI48",
    "RI-50": "R2-REPL-RI50", "RI-51": "R2-REPL-RI51",
}


def _check(cond: bool, msg: str) -> None:
    if not cond:
        raise AssertionError(msg)


def _baseline_entries() -> dict[str, dict[str, Any]]:
    ctx = H.CTX
    if ctx is None:
        raise AssertionError("harness context not initialized")
    return {
        e["case_id"]: e for e in ctx.baseline.get("known_failures", [])
        if isinstance(e, dict) and isinstance(e.get("case_id"), str)
    }


def _known_vm_cases(specs: dict[str, Any], *, unordered: bool = False, min_rows: int = 1) -> list[T.CaseResult]:
    ctx = H.CTX
    if ctx is None:
        raise AssertionError("harness context not initialized")
    entries = _baseline_entries()
    out: list[T.CaseResult] = []
    for r in ctx.results:
        if r.case_id in specs or r.case_id not in entries:
            continue
        if entries[r.case_id].get("defect") != "B03":
            continue
        if r.status is not T.Status.VALUE_MISMATCH:
            continue
        if not isinstance(r.observed, dict) or not isinstance(r.observed.get("rows"), list):
            continue
        if len(r.observed["rows"]) < min_rows:
            continue
        if unordered and (r.notes or {}).get("ordered") is not False:
            continue
        out.append(r)
    out.sort(key=lambda r: r.case_id)
    return out


def _diag_code(stderr: str) -> str | None:
    for line in reversed(stderr.strip().splitlines()):
        s = line.strip()
        if s.startswith("{"):
            try:
                d = json.loads(s)
            except Exception:
                d = None
            if isinstance(d, dict) and isinstance(d.get("code"), str):
                return d["code"]
    m = re.search(r"error\[([a-z0-9_]+)\]", stderr)
    if m:
        return m.group(1)
    return None


def _dialect_split_checks() -> dict[str, Any]:
    verified_b = 0
    a_rejected = 0
    for target in T.DIALECT_TARGETS:
        for probe in ("A", "B"):
            outcome = R.STATE.compiler.compile(T.DIALECT_SOURCES[probe], target)
            if target == "sql.sqlite" and probe == "B":
                _check(
                    not outcome.ok and _diag_code(outcome.stderr) == "target_identifier_collision",
                    f"sqlite/B expected target_identifier_collision, got rc={outcome.rc} stderr={outcome.stderr[:120]}",
                )
                continue
            if probe == "A":
                _check(
                    not outcome.ok and _diag_code(outcome.stderr) == "schema_required_for_overwrite",
                    f"{target}/A expected schema_required_for_overwrite, got rc={outcome.rc} stderr={outcome.stderr[:120]}",
                )
                _check(
                    target in outcome.stderr and "field 'amount'" in outcome.stderr,
                    f"{target}/A diagnostic must name target and field",
                )
                a_rejected += 1
                continue
            _check(outcome.ok, f"{target}/B compile failed rc={outcome.rc}")
            shape = T.verify_dialect_probe_shape(outcome.sql, "B", target)
            _check(
                shape["status"] == "STRUCTURE_VERIFIED",
                f"{target}/B structure={shape['status']} {shape['findings']}",
            )
            verified_b += 1
    dialect_results = [r for r in R.STATE.seed_results if r.group == "dialect"]
    _check(len(dialect_results) == 26, f"dialect results={len(dialect_results)}")
    match_count = sum(1 for r in dialect_results if r.status is T.Status.MATCH)
    reject_count = sum(1 for r in dialect_results if r.status is T.Status.COMPILE_REJECTED)
    _check(match_count == 12 and reject_count == 14, f"dialect split match={match_count} reject={reject_count}")
    for r in dialect_results:
        if r.status is T.Status.MATCH:
            _check(
                r.notes.get("structure_status") == "STRUCTURE_VERIFIED"
                and r.notes.get("engine_status") == "NOT_EXECUTED"
                and r.notes.get("engine_executed") is False,
                f"{r.case_id} unexecuted non-sqlite evidence mismatch",
            )
        else:
            _check(r.notes.get("engine_status") != "ENGINE_EXECUTED", f"{r.case_id} rejected case claims engine execution")
    return {"verified_b": verified_b, "a_rejected": a_rejected, "match": match_count, "reject": reject_count}


def compute_replacements(adapter: "Round2AuthorizationAdapter") -> tuple[dict[str, dict[str, Any]], dict[str, Any]]:
    """Run independent replacement checks for every failing frozen obligation."""
    results: dict[str, dict[str, Any]] = {}
    extra: dict[str, Any] = {}
    CTX = H.CTX
    if CTX is None:
        raise AssertionError("harness context not initialized")

    def run_id(fid: str, fn) -> None:
        try:
            detail = fn()
            results[fid] = {
                "replacement_id": REPLACEMENT_IDS[fid], "ok": True,
                "detail": str(detail), "error": None,
            }
        except Exception as exc:  # noqa: BLE001
            results[fid] = {
                "replacement_id": REPLACEMENT_IDS[fid], "ok": False,
                "detail": None, "error": f"{type(exc).__name__}: {exc}",
            }

    def known_vm(unordered: bool = False, min_rows: int = 1) -> T.CaseResult:
        cands = _known_vm_cases(adapter.specs, unordered=unordered, min_rows=min_rows)
        _check(bool(cands), "no remaining known VALUE_MISMATCH fixture")
        return cands[0]

    # ---------------- FI replacements ----------------
    def fi01():
        orig = known_vm()
        _check(isinstance(orig.observed, dict) and isinstance(orig.observed.get("rows"), list), "fixture rows")
        mutated = copy.deepcopy(CTX.results)
        res = H.by_id(mutated, orig.case_id)
        res.observed["rows"] = [[-999999]]
        ev = H.eval_full(mutated)
        _check(ev.exit_code == 1, f"expected exit 1, got {ev.exit_code}")
        _check(ev.baseline_diff is not None and not ev.baseline_diff["matched"], "baseline must drift")
        cls = ev.baseline_diff["classifications"].get(orig.case_id)
        _check(cls == "CHANGED_FAILURE", f"expected CHANGED_FAILURE, got {cls}")
        _check(any("failure_signature" in e for e in ev.baseline_diff["drift_errors"]), "drift must mention failure_signature")
        return f"{orig.case_id}: known VALUE_MISMATCH worsened -> CHANGED_FAILURE exit 1"
    run_id("FI-01", fi01)

    def fi10():
        fault_compiler = H.FaultDownstreamCompiler(R.STATE.compiler)
        got = {r.case_id: r for r in T.run_lineage_cases(R.STATE.bin_path, fault_compiler)}
        join_res = got["LINEAGE-AGREE-JOIN"]
        _check(join_res.status is T.Status.SQL_EXECUTION_ERROR, f"JOIN expected SQL_EXECUTION_ERROR, got {join_res.status}")
        _check("SQL_ERROR" not in json.dumps(join_res.observed, default=str), "must not encode error as value")
        t01 = got["LINEAGE-AGREE-T01"]
        _check(
            t01.status is T.Status.COMPILE_REJECTED
            and "error[schema_required_for_overwrite]" in t01.detail,
            f"T01 expected structured schema_required diagnostic, got {t01.status}: {t01.detail[:160]}",
        )
        mutated = H.replace_results(copy.deepcopy(CTX.results), [join_res])
        ev = H.eval_full(mutated)
        _check(ev.exit_code == 1, f"expected exit 1, got {ev.exit_code}")
        _check(
            ev.baseline_diff["classifications"]["LINEAGE-AGREE-JOIN"] == "CHANGED_FAILURE",
            f"JOIN classification={ev.baseline_diff['classifications'].get('LINEAGE-AGREE-JOIN')}",
        )
        return "LINEAGE-AGREE-JOIN SQL_EXECUTION_ERROR -> CHANGED_FAILURE; LINEAGE-AGREE-T01 retains struct diagnostic"
    run_id("FI-10", fi10)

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

    def fi15():
        for sql, expected in shape_cases:
            got = T.analyze_sql_shape(sql)["has_output_wildcard"]
            _check(got is expected, f"shape {sql!r}: expected {expected}, got {got}")
        split = _dialect_split_checks()
        return f"8 shape cases unchanged; dialect split {split['match']} MATCH / {split['reject']} structured diagnostics (12 B verified, 13 A schema_required, sqlite B collision)"
    run_id("FI-15", fi15)

    def fi18():
        orig = known_vm()
        stale_sig = T.compute_failure_signature(orig)
        mutated = copy.deepcopy(CTX.results)
        res = H.by_id(mutated, orig.case_id)
        res.observed["rows"] = [[-123456]]
        res.detail = orig.detail
        res.notes = dict(orig.notes or {})
        res.notes["failure_signature"] = stale_sig
        ev = H.eval_full(mutated)
        _check(ev.exit_code == 1 and not ev.baseline_diff["matched"], "stale signature must not hide drift")
        _check(ev.baseline_diff["classifications"][orig.case_id] == "CHANGED_FAILURE", "must be CHANGED_FAILURE")
        _check(any("failure_signature" in e for e in ev.baseline_diff["drift_errors"]), "drift must mention signature")
        return f"{orig.case_id}: stale stored signature ignored; recomputed drift detected"
    run_id("FI-18", fi18)

    def fi20():
        ids = ["D0-CLOSED-T01-C03-VIEW", "D0-CLOSED-T01-C03-CTAS"]
        subset = [H.by_id(CTX.results, cid) for cid in ids]
        ev_missing = H.eval_partial([subset[0]], ids)
        _check(ev_missing.exit_code == 2, f"missing requested case must exit 2, got {ev_missing.exit_code}")
        _check(any("missing result case" in e for e in ev_missing.coverage_errors), "missing result case error expected")
        ev_ok = H.eval_partial(subset, ids)
        _check(ev_ok.exit_code == 0, f"complete partial good cases should exit 0, got {ev_ok.exit_code}")
        _check(ev_ok.baseline_diff is not None and ev_ok.baseline_diff["matched"], "partial baseline should match")
        known = known_vm()
        kcopy = copy.deepcopy(known)
        ev_known = H.eval_partial([kcopy], [known.case_id])
        _check(ev_known.exit_code == 0, f"partial known failure matching should exit 0, got {ev_known.exit_code}")
        tampered = copy.deepcopy(known)
        tampered.observed["rows"] = [[-999999]]
        ev_t = H.eval_partial([tampered], [known.case_id])
        _check(ev_t.exit_code == 1, "partial must validate selected known-failure signature")
        _check(ev_t.baseline_diff["classifications"][known.case_id] == "CHANGED_FAILURE", "partial signature drift classification")
        return f"partial coverage/missing exit2; known signature drift via {known.case_id}"
    run_id("FI-20", fi20)

    def fi22():
        orig = known_vm(unordered=True, min_rows=2)
        _check(orig.notes.get("ordered") is False, "precondition unordered")
        mutated = copy.deepcopy(CTX.results)
        res = H.by_id(mutated, orig.case_id)
        res.observed["rows"] = list(reversed(res.observed["rows"]))
        _check(
            T.compute_failure_signature(orig) == T.compute_failure_signature(res),
            "unordered signature must be invariant to row order",
        )
        ev = H.eval_full(mutated)
        _check(ev.exit_code == 0 and ev.baseline_diff["matched"], "reordered unordered rows must not drift")
        _check(ev.baseline_diff["classifications"][orig.case_id] == "KNOWN_FAILURE", "still KNOWN_FAILURE")
        good = H.by_id(CTX.results, "D0-CLOSED-T01-C01-VIEW")
        _check(good.status is T.Status.MATCH, "precondition good MATCH")
        ev2 = H.eval_full(copy.deepcopy(CTX.results))
        _check(ev2.exit_code == 0, "control baseline still matches")
        return f"{orig.case_id}: unordered row multiset reorder signature-neutral; KNOWN_FAILURE unchanged"
    run_id("FI-22", fi22)

    def fi24():
        for expected, observed in (
            ([(None,)], [(0,)]), ([(1,)], [("1",)]), ([(True,)], [(1,)]), ([(1,)], [(1.0,)]),
        ):
            status, _ = T.classify_relation(["amount"], expected, ["amount"], observed, False)
            _check(status is T.Status.VALUE_MISMATCH, f"{expected} vs {observed} should mismatch")
        orig = known_vm()
        mutated = copy.deepcopy(CTX.results)
        res = H.by_id(mutated, orig.case_id)
        row = res.observed["rows"][0][0]
        _check(isinstance(row, int) and not isinstance(row, bool), "fixture first value must be int")
        res.observed["rows"] = [[float(row)]]
        _check(
            T.compute_failure_signature(orig) != T.compute_failure_signature(res),
            "int and float signatures must differ",
        )
        ev = H.eval_full(mutated)
        _check(ev.exit_code == 1, "type change drift must exit 1")
        _check(ev.baseline_diff["classifications"][orig.case_id] == "CHANGED_FAILURE", "type drift CHANGED_FAILURE")
        return f"type distinctions preserved; {orig.case_id} int -> float signature drift"
    run_id("FI-24", fi24)

    def fi26():
        res = H.agreement_with_sql("SELECT 60 AS s UNION ALL SELECT 1000")
        _check(res.status is T.Status.SHAPE_MISMATCH, f"expected SHAPE_MISMATCH, got {res.status}: {res.detail}")
        _check("scalar_row_count_mismatch" in res.detail, f"detail={res.detail}")
        stock = H.by_id(CTX.results, "LINEAGE-AGREE-T01")
        _check(stock.status is T.Status.COMPILE_REJECTED, f"stock contract changed: {stock.status}")
        ev = H.eval_full(H.replace_results(copy.deepcopy(CTX.results), [res]))
        _check(ev.exit_code == 1, f"expected exit 1, got {ev.exit_code}")
        cls = ev.baseline_diff["classifications"]["LINEAGE-AGREE-T01"]
        _check(cls == "CHANGED_FAILURE", f"classification={cls}")
        return f"extra scalar row -> SHAPE_MISMATCH; LINEAGE-AGREE-T01 injected SHAPE_MISMATCH -> {cls}"
    run_id("FI-26", fi26)

    def fi56():
        def mutate(doc: dict) -> None:
            src = doc["columns"][0]["sources"][0]
            src["table_alias"] = "bogus"
            src["qualified_name"] = "bogus.amount"
        # Validate structural detection directly (lineage doc validator), then
        # confirm the real CLI now rejects the affected agreement materialization
        # with the authorized structured diagnostic instead of a wrong result.
        spec = T.LINEAGE_SPECS["LINEAGE-T01"]
        base = H.real_lineage_doc("LINEAGE-T01")
        ok_real, findings_real = T.validate_lineage_doc(base, spec)
        _check(ok_real, f"real LINEAGE-T01 lineage must pass: {findings_real}")
        mutated_doc = copy.deepcopy(base)
        mutate(mutated_doc)
        ok_bad, findings_bad = T.validate_lineage_doc(mutated_doc, spec)
        _check(not ok_bad, "forged lineage mutation accepted")
        _check(any("qualified_name_inconsistent" in f for f in findings_bad), f"missing qualified_name_inconsistent: {findings_bad}")
        agree = H.by_id(CTX.results, "LINEAGE-AGREE-T01")
        _check(
            agree.status is T.Status.COMPILE_REJECTED
            and "error[schema_required_for_overwrite]" in agree.detail,
            f"LINEAGE-AGREE-T01 expected structured pre-contract diagnostic, got {agree.status}",
        )
        _check(
            "SQL_ERROR" not in json.dumps(agree.observed, default=str),
            "agreement diagnostic must not encode SQL_ERROR as value",
        )
        return "forged qualified_name still rejected (qualified_name_inconsistent); linked agreement materialization is authorized structured COMPILE_REJECTED"
    run_id("FI-56", fi56)

    def fi58():
        # Pure structural negative matrix over real LINEAGE-T01 / LINEAGE-JOIN docs.
        t01_doc = H.real_lineage_doc("LINEAGE-T01")
        join_doc = H.real_lineage_doc("LINEAGE-JOIN")
        join_src = join_doc["columns"][0]["sources"][0]
        pure_variants = [
            ("L-F01-alias-only", "LINEAGE-T01", lambda d: d["columns"][0]["sources"][0].update(table_alias="bogus"), "unexpected_source_relation"),
            ("L-F02-qualified-only", "LINEAGE-T01", lambda d: d["columns"][0]["sources"][0].update(qualified_name="bogus.amount"), "qualified_name_inconsistent"),
            ("L-F03-both-forged", "LINEAGE-T01", lambda d: d["columns"][0]["sources"][0].update(table_alias="bogus", qualified_name="bogus.amount"), "qualified_name_inconsistent"),
            ("L-F06-duplicate-table-id", "LINEAGE-T01", lambda d: d["source_tables"].append({"kind": "extern_table", "table_id": d["source_tables"][0]["table_id"], "path": ["other"], "name": "other"}), "duplicate_source_table_id"),
            ("L-F09-collapse-ref-ids", "LINEAGE-JOIN", lambda d: d["predicate_sources"][0].update(table_ref_id=d["predicate_sources"][1]["table_ref_id"]), "table_ref_conflict"),
            ("L-F12-forged-predicate-alias", "LINEAGE-JOIN", lambda d: d["predicate_sources"][0].update(table_alias="bogus", qualified_name="bogus.id"), "unexpected_source_relation"),
            ("L-F13-missing-source", "LINEAGE-T01", lambda d: d["columns"][0].update(sources=[]), "missing_sources"),
            ("L-F13-duplicate-source", "LINEAGE-T01", lambda d: d["columns"][0]["sources"].append(copy.deepcopy(d["columns"][0]["sources"][0])), "duplicate_source_entries"),
            ("L-F13-extra-source", "LINEAGE-T01", lambda d: d["columns"][0]["sources"].append(copy.deepcopy(join_src)), "unexpected_sources"),
            ("L-F14-table-id-bool", "LINEAGE-T01", lambda d: d["columns"][0]["sources"][0].update(table_id=True), "invalid_table_id"),
            ("L-F14-table-id-string", "LINEAGE-T01", lambda d: d["columns"][0]["sources"][0].update(table_id="0"), "invalid_table_id"),
            ("L-F14-ref-id-bool", "LINEAGE-T01", lambda d: d["columns"][0]["sources"][0].update(table_ref_id=True), "invalid_table_ref_id"),
            ("L-F14-ref-id-none", "LINEAGE-T01", lambda d: d["columns"][0]["sources"][0].update(table_ref_id=None), "invalid_table_ref_id"),
            ("L-F15-qualified-right-column-wrong", "LINEAGE-T01", lambda d: d["columns"][0]["sources"][0].update(column="wrong"), "qualified_name_inconsistent"),
            ("L-F16-role-wrong", "LINEAGE-T01", lambda d: d["columns"][0]["sources"][0].update(role="derived"), "missing_sources"),
            ("L-F16-kind-wrong", "LINEAGE-T01", lambda d: d["columns"][0]["sources"][0].update(kind="cte"), "invalid_source_kind"),
            ("L-F16-wildcard-wrong", "LINEAGE-T01", lambda d: d["columns"][0]["sources"][0].update(is_wildcard=True), "missing_sources"),
            ("L-F17-missing-ref-field", "LINEAGE-T01", lambda d: d["columns"][0]["sources"][0].pop("table_ref_id"), "missing_field:table_ref_id"),
            ("L-F17-missing-qualified", "LINEAGE-T01", lambda d: d["columns"][0]["sources"][0].pop("qualified_name"), "missing_field:qualified_name"),
            ("L-F18-alias-swap-cross-instance", "LINEAGE-JOIN", lambda d: d["predicate_sources"][0].update(table_alias="u"), "unexpected_source_relation"),
            ("L-F18-source-table-kind", "LINEAGE-T01", lambda d: d["source_tables"][0].update(kind="cte"), "invalid_source_table_kind"),
            ("L-F18-predicate-qualified-forged", "LINEAGE-JOIN", lambda d: d["predicate_sources"][0].update(qualified_name="u.id"), "qualified_name_inconsistent"),
            ("L-F18-ref-split-output-predicate", "LINEAGE-JOIN", lambda d: d["predicate_sources"][1].update(table_ref_id=0), "table_ref_conflict"),
            ("L-F18-empty-alias", "LINEAGE-T01", lambda d: d["columns"][0]["sources"][0].update(table_alias=""), "invalid_table_alias"),
            ("L-F18-table-path-empty", "LINEAGE-T01", lambda d: d["columns"][0]["sources"][0].update(table_path=[]), "invalid_table_path"),
        ]
        for label, cid, mutate, needle in pure_variants:
            doc = H.real_lineage_doc(cid)
            mutate(doc)
            ok, findings = T.validate_lineage_doc(doc, T.LINEAGE_SPECS[cid])
            _check(not ok, f"[{label}] accepted")
            _check(any(needle in f for f in findings), f"[{label}] missing {needle!r}: {findings}")
        # Full-801 lineage injection on LINEAGE-JOIN still behaves exactly as the
        # frozen helper expects (both JOIN and AGREE-JOIN become COLUMN_IDENTITY_MISMATCH).
        join_detail = H.full_lineage_injection(
            "LINEAGE-JOIN",
            lambda d: d["predicate_sources"][0].update(
                table_ref_id=d["predicate_sources"][1]["table_ref_id"]
            ),
        )
        _check(
            "NEW_FAILURE" in join_detail and "COLUMN_IDENTITY_MISMATCH" in join_detail,
            f"[L-F07-shared-ref] {join_detail}",
        )
        # Full-801 lineage injection on LINEAGE-T01: the mutated lineage doc still
        # fails static validation and makes T01 a NEW_FAILURE COLUMN_IDENTITY_MISMATCH;
        # the linked agreement case keeps its authorized structured diagnostic.
        t01_mutate = lambda d: d["columns"][0]["sources"][0].update(
            table_alias="bogus", qualified_name="bogus.amount"
        )
        t01_base = H.real_lineage_doc("LINEAGE-T01")
        ok_real, findings_real = T.validate_lineage_doc(t01_base, T.LINEAGE_SPECS["LINEAGE-T01"])
        _check(ok_real, f"real LINEAGE-T01 lineage must pass: {findings_real}")
        t01_mutated = copy.deepcopy(t01_base)
        t01_mutate(t01_mutated)
        ok_bad, findings_bad = T.validate_lineage_doc(t01_mutated, T.LINEAGE_SPECS["LINEAGE-T01"])
        _check(not ok_bad and any("qualified_name_inconsistent" in f for f in findings_bad), f"T01 mutation findings={findings_bad}")

        def runner(source: str):
            for cid, sp in T.LINEAGE_SPECS.items():
                if source == sp["query"]:
                    if cid == "LINEAGE-T01":
                        return copy.deepcopy(t01_mutated), "", ""
                    return H.real_lineage_doc(cid), "", ""
            raise AssertionError(f"unexpected lineage source: {source!r}")

        injected = T.run_lineage_cases(
            R.STATE.bin_path, R.STATE.compiler, lineage_runner=runner
        )
        t01_inj = H.by_id(injected, "LINEAGE-T01")
        agree_inj = H.by_id(injected, "LINEAGE-AGREE-T01")
        _check(
            t01_inj.status is T.Status.COLUMN_IDENTITY_MISMATCH,
            f"LINEAGE-T01 injected got {t01_inj.status}: {t01_inj.detail}",
        )
        _check(
            agree_inj.status is T.Status.COMPILE_REJECTED
            and "error[schema_required_for_overwrite]" in agree_inj.detail,
            f"LINEAGE-AGREE-T01 injected got {agree_inj.status}: {agree_inj.detail[:160]}",
        )
        _check(
            "SQL_ERROR" not in json.dumps(agree_inj.observed, default=str),
            "agreement diagnostic must not encode SQL_ERROR as value",
        )
        _check(
            T.canonical_json(agree_inj.expected) == T.canonical_json(
                H.by_id(R.STATE.seed_results, "LINEAGE-AGREE-T01").expected
            ),
            "LINEAGE-AGREE-T01 expected scalar must be unchanged",
        )
        summary = T.validate_full_injection(
            R.STATE.seed_results, [t01_inj], R.STATE.inventory, R.STATE.obligations,
            R.STATE.baseline,
            expected_status={"LINEAGE-T01": T.Status.COLUMN_IDENTITY_MISMATCH},
            expected_classification={"LINEAGE-T01": "NEW_FAILURE"},
            expected_affected_ids={"LINEAGE-T01"},
            injection_count=1, expected_injection_count=1,
        )
        _check("NEW_FAILURE" in "NEW_FAILURE" and summary["baseline_exit"] == 1, f"T01 injection summary={summary}")
        agree_t01 = H.by_id(CTX.results, "LINEAGE-AGREE-T01")
        agree_join = H.by_id(CTX.results, "LINEAGE-AGREE-JOIN")
        _check(agree_t01.status is T.Status.COMPILE_REJECTED and "error[schema_required_for_overwrite]" in agree_t01.detail, "T01 agreement diagnostic contract")
        _check(agree_join.status is T.Status.COLUMN_IDENTITY_MISMATCH, "JOIN agreement baseline failure contract")
        return f"{len(pure_variants)} pure lineage negative variants rejected; full injections T01/JOIN NEW_FAILURE; agreement diagnostics retained"
    run_id("FI-58", fi58)

    def fi65():
        # Lexical shape checks for N01..N12 still detect every negative variant
        # directly through the frozen shape verifier. Full-801 injection is
        # re-executed on the still-MATCH Probe B control (mysql B).
        checks = [
            ("N01", "sql.mysql", "A", "SELECT id, amount * 2 AS amount, dept FROM t /*! WHERE 1=0 */", "executable_comment_unsupported"),
            ("N04", "sql.postgres", "A", "SELECT id, amount * 2.0000000000000001 AS amount, dept FROM t", "numeric_literal_not_proven:2.0000000000000001"),
            ("N06", "sql.postgres", "A", "SELECT id, amount * 2.0 AS amount, dept FROM t", "numeric_literal_not_proven:2.0"),
            ("N08", "sql.postgres", "A", 'SELECT A.id, A.amount * 2 AS amount, A.dept FROM t AS "A"', "probe_unbound_column_qualifier:A"),
            ("N09", "sql.postgres", "A", 'SELECT A.*, A.amount * 2 AS amount FROM t AS "A"', "probe_unbound_wildcard_qualifier:A"),
            ("N10", "sql.postgres", "B", 'SELECT "A".id AS x, "A".amount AS "X" FROM t AS "a"', "probe_unbound_column_qualifier:A"),
            ("N11", "sql.postgres", "B", "SELECT id AS x, amount AS X FROM t", "probe_item1_alias_mismatch"),
            ("N12", "sql.postgres", "A", 'SELECT A.id, A.amount * 2.0 AS amount, A.dept FROM t AS "A"', "probe_unbound_column_qualifier:A"),
        ]
        for label, target, probe, sql, needle in checks:
            shape = T.verify_dialect_probe_shape(sql, probe, target)
            _check(shape["status"] in ("STRUCTURE_MISMATCH", "STRUCTURE_UNCERTAIN"), f"[{label}] shape={shape}")
            _check(any(needle in f for f in shape["findings"]), f"[{label}] missing {needle}: {shape['findings']}")
        # Full-801 negative injection on a still-MATCH Probe B control.
        ctrl = H.by_id(CTX.results, "DIALECT-sql.mysql-B")
        _check(ctrl.status is T.Status.MATCH, "mysql/B control must remain MATCH")
        detail = H.assert_full_negative_dialect(
            "sql.mysql", "B", "SELECT id AS x, amount AS `X` FROM t /*!50000 LIMIT 1 */",
            needle="executable_comment_unsupported", expected_status=T.Status.OPEN_QUESTION,
        )
        _check("NEW_FAILURE" in detail, f"mysql/B negative injection detail={detail}")
        # Probe A controls are authorized structured rejections, not silent wrong output.
        a_ctrl = H.by_id(CTX.results, "DIALECT-sql.postgres-A")
        _check(a_ctrl.status is T.Status.COMPILE_REJECTED and "error[schema_required_for_overwrite]" in a_ctrl.detail, "postgres/A authorized diagnostic")
        return "N01..N12 lexical shapes rejected; mysql/B full negative injection NEW_FAILURE; A controls authorized diagnostics"
    run_id("FI-65", fi65)

    def fi66():
        mismatch_variants = [
            ("F-N01", "A", "SELECT id, amount * 2 AS amount, dept FROM t /* outer /* inner */ -- */ WHERE 1=0", "sql_trailing_clause:WHERE"),
            ("F-N02", "A", "SELECT id, amount * 2 AS amount, dept FROM t /* a /* b /* c */ -- */ -- */ WHERE id > 0", "sql_trailing_clause:WHERE"),
            ("F-N03", "A", "SELECT id, amount * 2 AS amount, dept FROM t /* outer /* inner */ -- */ LIMIT 1", "sql_trailing_clause:LIMIT"),
            ("F-N04", "B", "SELECT id AS x, amount AS \"X\"\nFROM t /* a /* b */ -- */ WHERE 1=0", "WHERE"),
            ("F-N07", "A", "SELECT id,\n  amount * 2 AS amount,\n  dept\nFROM t /* a\n/* b */\n-- */\nWHERE 1=0", "WHERE"),
            ("F-N08", "A", "SELECT id, amount * 2 AS amount, dept FROM t /* l1 /* l2 /* l3 /* l4 */ l3 */ l2 */ l1 */ ORDER BY id", "sql_trailing_clause:ORDER"),
        ]
        for label, probe, sql, needle in mismatch_variants:
            res = T.verify_dialect_probe_shape(sql, probe, "sql.postgres")
            _check(res["status"] == "STRUCTURE_MISMATCH", f"[{label}] expected MISMATCH, got {res['status']}")
            _check(any(needle in f for f in res["findings"]), f"[{label}] missing {needle!r}: {res['findings']}")
        for label, probe, sql in (
            ("F-N05", "A", "SELECT id, amount * 2 AS amount, dept\nFROM t /* a /* b */"),
            ("F-N06", "A", "SELECT id, amount * 2 AS amount, dept\nFROM t /* a /* b /* c */ */"),
            ("F-N08-B", "B", "SELECT id AS x, amount AS \"X\" FROM t /* a /* b /* c */"),
        ):
            res = T.verify_dialect_probe_shape(sql, probe, "sql.postgres")
            _check(res["status"] == "STRUCTURE_UNCERTAIN", f"[{label}] expected UNCERTAIN, got {res['status']}")
            _check(any("unterminated_block_comment" in f for f in res["findings"]), f"[{label}] missing unterminated")
        mysql_same = "SELECT id, amount * 2 AS amount, dept FROM t /* outer /* inner */ */"
        _check(T.verify_dialect_probe_shape(mysql_same, "A", "sql.mysql")["status"] == "STRUCTURE_MISMATCH", "mysql nested comment behavior changed")
        _check(T.verify_dialect_probe_shape(mysql_same, "A", "sql.postgres")["status"] == "STRUCTURE_VERIFIED", "postgres nested comment behavior changed")
        # Full-801 negative injection on still-MATCH Probe B control (postgres B).
        ctrl = H.by_id(CTX.results, "DIALECT-sql.postgres-B")
        _check(ctrl.status is T.Status.MATCH, "postgres/B control must remain MATCH")
        detail = H.assert_full_negative_dialect(
            "sql.postgres", "B", 'SELECT id AS x, amount AS "X"\nFROM t /* a /* b */ -- */ WHERE 1=0',
            needle="sql_trailing_clause:WHERE", expected_status=T.Status.SHAPE_MISMATCH,
        )
        _check("NEW_FAILURE" in detail, f"postgres/B negative detail={detail}")
        return "nested-comment mismatch/unclosed checks unchanged; postgres/B full negative injection NEW_FAILURE"
    run_id("FI-66", fi66)

    def fi67():
        variants = [
            ("A", 'SELECT id, amount * 2 AS amount, dept FROM t AS ""'),
            ("B", 'SELECT id AS x, amount AS "X" FROM t AS ""'),
            ("A", 'SELECT "".id AS x, "".amount AS "X" FROM t AS ""'),
            ("B", 'SELECT id AS "", amount AS "X" FROM t'),
            ("A", 'SELECT "", amount * 2 AS amount, dept FROM t'),
            ("A", 'SELECT id, "" * 2 AS amount, dept FROM t'),
            ("A", 'SELECT "".*, amount * 2 AS amount FROM t'),
            ("A", 'SELECT id, amount * 2 AS amount, dept FROM ""'),
            ("B", 'SELECT id AS x, amount AS "X" FROM "".""'),
        ]
        for probe, sql in variants:
            res = T.verify_dialect_probe_shape(sql, probe, "sql.postgres")
            _check(res["status"] == "STRUCTURE_UNCERTAIN", f"expected UNCERTAIN, got {res['status']}")
            _check(any("zero_length_delimited_identifier" in f for f in res["findings"]), f"missing zero-length: {res['findings']}")
        _check(T._tokenize_sql('SELECT "" FROM t', "sql.postgres") is None, "postgres empty identifier must fail lexing")
        str_tokens = T._tokenize_sql("SELECT '' FROM t", "sql.postgres")
        _check(str_tokens is not None and ("STRING", "''") in str_tokens, "empty string literal lexing changed")
        space_tokens = T._tokenize_sql('SELECT " " FROM t', "sql.postgres")
        _check(space_tokens is not None and ("IDENT_DQ", " ") in space_tokens, "single-space identifier lexing changed")
        # Full-801 negative injection on still-MATCH Probe B control.
        ctrl = H.by_id(CTX.results, "DIALECT-sql.postgres-B")
        _check(ctrl.status is T.Status.MATCH, "postgres/B control must remain MATCH")
        detail = H.assert_full_negative_dialect(
            "sql.postgres", "B", 'SELECT id AS x, amount AS "X" FROM "".""',
            needle="zero_length_delimited_identifier", expected_status=T.Status.OPEN_QUESTION,
        )
        _check("NEW_FAILURE" in detail, f"postgres/B negative detail={detail}")
        return "9 empty-identifier variants UNCERTAIN; token-kind separation preserved; postgres/B full negative NEW_FAILURE"
    run_id("FI-67", fi67)

    # ---------------- RI replacements ----------------
    def ri14():
        for cid in ("B04-04-MID-VIEW", "B04-04-MID-CTAS", "B04-04-VIEW", "B04-04-CTAS"):
            res = H.by_id(R.STATE.seed_results, cid)
            _check(res.status is T.Status.MATCH, f"real control {cid} got {res.status}: {res.detail}")
        res = T.run_simple_query(
            R.FixedSQLCompiler("SELECT id AS x, amount AS xx FROM t", R.STATE.bin_path),
            "RI14-DISTINCT-NAMES", "repair", "ignored", T.DATA_D0,
            ("x", "xx"), [(1, 9), (2, 2), (3, 13), (4, 6)], False, "INV-06",
        )
        _check(res.status is T.Status.MATCH, f"distinct-name query got {res.status}: {res.detail}")
        b04 = H.by_id(R.STATE.seed_results, "B04-01-MID-VIEW")
        _check(b04.status is T.Status.COMPILE_REJECTED, f"B04-01 expected COMPILE_REJECTED, got {b04.status}")
        _check(
            "error[target_identifier_collision]" in b04.detail
            and "target sql.sqlite" in b04.detail and "'x'" in b04.detail and "'X'" in b04.detail,
            f"B04-01 expected structured collision diagnostic: {b04.detail[:160]}",
        )
        return "x/xx controls MATCH + real SQLite; B04-01-MID-VIEW structured target_identifier_collision verified"
    run_id("RI-14", ri14)

    def scenario_b():
        cid = "D0-OPEN-T01-C03-VIEW"
        original = H.by_id(R.STATE.seed_results, cid)
        _check(original.status is T.Status.COMPILE_REJECTED and "error[schema_required_for_overwrite]" in original.detail, f"precondition changed: {original.status}")
        repaired = R.repair_matrix_case("D0", "OPEN", "T01", "C03", "VIEW")
        _check(repaired.case_id == cid, f"unexpected id {repaired.case_id}")
        _check(repaired.status is T.Status.MATCH, f"repaired got {repaired.status}: {repaired.detail}")
        _check(isinstance(repaired.observed, dict) and repaired.observed.get("rows") == [[60]], f"repaired observed={repaired.observed}")
        strict = R.eval_partial([repaired], [cid], mode="strict")
        _check(strict.exit_code == 0, f"partial strict expected exit 0, got {strict.exit_code}")
        full = R.eval_full(H.replace_results(copy.deepcopy(R.STATE.seed_results), [repaired]))
        _check(full.exit_code == 1, f"full baseline expected exit 1, got {full.exit_code}")
        cls = full.baseline_diff["classifications"][cid]
        _check(cls == "UNEXPECTED_PASS", f"expected UNEXPECTED_PASS, got {cls}")
        return "real schema repair of T01/C03 -> MATCH 60; full baseline UNEXPECTED_PASS; partial strict exit 0"
    run_id("SCENARIO-B", scenario_b)

    def ri26():
        split = _dialect_split_checks()
        return f"26 real CLI outputs: {split['verified_b']} B STRUCTURE_VERIFIED; {split['a_rejected']} A schema_required; sqlite B target_identifier_collision; 12 MATCH / 14 rejected, 0 sqlite engine executions claimed"
    run_id("RI-26", ri26)

    def ri36():
        a_res = H.by_id(R.STATE.seed_results, "DIALECT-sql.postgres-A")
        _check(a_res.status is T.Status.COMPILE_REJECTED and "error[schema_required_for_overwrite]" in a_res.detail and "target sql.postgres" in a_res.detail, "postgres/A diagnostic contract")
        shape = T.verify_dialect_probe_shape("SELECT a.*, a.amount * 2 AS amount FROM t AS a", "A", "sql.postgres")
        _check(shape["status"] == "STRUCTURE_VERIFIED", f"wildcard-alias SQL structure={shape}")
        res, summary = R.run_dialect_positive_injection(
            "sql.postgres", "B", 'SELECT t.id AS x, t.amount AS "X" FROM t',
            label="r2-full-positive-postgres-B",
        )
        _check(res.status is T.Status.MATCH, f"postgres/B got {res.status}: {res.detail}")
        _check(summary["baseline_exit"] == 0 and summary["strict_added"] == [] and summary["strict_removed"] == [], f"summary={summary}")
        _check(res.notes.get("engine_status") == "NOT_EXECUTED", "non-sqlite must not claim execution")
        return "postgres/A wildcard-alias SQL STRUCTURE_VERIFIED + authorized diagnostic; full-801 positive injection re-run on postgres/B MATCH"
    run_id("RI-36", ri36)

    def ri37():
        details = []
        for target, probe, sql in (
            ("sql.postgres", "B", 'SELECT t.id AS x, t.amount AS "X" FROM t'),
            ("sql.mysql", "B", "SELECT `a`.`id` AS `x`, `a`.`amount` AS `X` FROM `t` AS `a`"),
        ):
            res, summary = R.run_dialect_positive_injection(
                target, probe, sql, label=f"r2-full-positive-{target}-{probe}"
            )
            _check(res.status is T.Status.MATCH, f"{target}/{probe} got {res.status}")
            _check(summary["baseline_exit"] == 0 and summary["strict_added"] == [] and summary["strict_removed"] == [], f"{target}/{probe} summary={summary}")
            details.append(f"{res.case_id}:MATCH/EXPECTED_MATCH")
        # SQLite clean positive shapes: structural verification + real execution.
        clean = "SELECT a.id, a.amount * 2 AS amount, a.dept FROM t AS a"
        R.verify_probe(clean, "A", "r2-sqlite-clean", target="sql.sqlite")
        cols, rows, engine = R.sqlite_exec_probe(
            'SELECT a.id AS x, a.amount AS "X" FROM t AS a', "B"
        )
        _check(engine["status"] == "OK" and cols == ["x", "X"] and rows == [[1, 9], [2, 2], [3, 13], [4, 6]], f"sqlite clean B execution mismatch: {engine} cols={cols} rows={rows}")
        details.append("sqlite clean A structure verified + B real execution OK")
        return "; ".join(details) + "; full-801 positive injections remain strict-delta 0"
    run_id("RI-37", ri37)

    def ri38():
        t01_mut = R.renumber_lineage(R.real_lineage_doc("LINEAGE-T01"), table_map={0: 7}, ref_map={0: 21})
        ok1, f1 = T.validate_lineage_doc(t01_mut, T.LINEAGE_SPECS["LINEAGE-T01"])
        _check(ok1, f"T01 renumber rejected: {f1}")
        join_mut = R.renumber_lineage(R.real_lineage_doc("LINEAGE-JOIN"), table_map={0: 7, 1: 9}, ref_map={0: 21, 1: 34})
        ok2, f2 = T.validate_lineage_doc(join_mut, T.LINEAGE_SPECS["LINEAGE-JOIN"])
        _check(ok2, f"JOIN renumber rejected: {f2}")
        s2 = R.run_lineage_positive_injection("LINEAGE-JOIN", join_mut, label="r2-full-positive-lineage-join-renumber")
        _check(s2["baseline_exit"] == 0 and s2["strict_added"] == [] and s2["strict_removed"] == [], f"JOIN renumber summary={s2}")
        # T01 full injection: LINEAGE-T01 remains EXPECTED_MATCH; linked agreement
        # materialization retains its structured diagnostic (no silent wrong value).
        t01_real = R.real_lineage_doc("LINEAGE-T01")
        t01_result = H.by_id(R.STATE.seed_results, "LINEAGE-T01")
        _check(t01_result.status is T.Status.MATCH, "LINEAGE-T01 control MATCH")
        agree = H.by_id(R.STATE.seed_results, "LINEAGE-AGREE-T01")
        _check(agree.status is T.Status.COMPILE_REJECTED and "error[schema_required_for_overwrite]" in agree.detail, "LINEAGE-AGREE-T01 structured diagnostic")
        _check(canon(t01_mut) != canon(t01_real), "T01 renumber identical to real doc")
        return "consistent internal-ID renumbering accepted for T01/JOIN; JOIN full injection strict-delta 0; T01 agreement structured diagnostic retained"
    run_id("RI-38", ri38)

    def ri40():
        control_id = "DIALECT-sql.postgres-B"
        control_result = H.by_id(R.STATE.seed_results, control_id)
        _check(control_result.status is T.Status.MATCH, "control must be MATCH")
        R.expect_guard_error(
            "unchanged-replacement",
            lambda: R.assert_full_positive_injection([copy.deepcopy(control_result)], expected_status={control_id: T.Status.MATCH}, label="noop"),
            "injection did not change actual result",
        )
        unknown = copy.deepcopy(control_result)
        unknown.case_id = "NOPE-UNKNOWN"
        R.expect_guard_error(
            "unknown-target",
            lambda: R.assert_full_positive_injection([unknown], expected_status={"NOPE-UNKNOWN": T.Status.MATCH}, label="unknown"),
            "unknown injection target",
        )
        dup1 = copy.deepcopy(control_result); dup1.notes = dict(dup1.notes); dup1.notes["debug_marker"] = "dup1"
        dup2 = copy.deepcopy(control_result); dup2.notes = dict(dup2.notes); dup2.notes["debug_marker"] = "dup2"
        R.expect_guard_error(
            "duplicate-ids",
            lambda: R.assert_full_positive_injection([dup1, dup2], expected_status={control_id: T.Status.MATCH}, label="duplicate"),
            "duplicate replacement IDs",
        )
        changed = copy.deepcopy(control_result); changed.notes = dict(changed.notes); changed.notes["debug_marker"] = "changed"
        R.expect_guard_error(
            "injection-count-miss",
            lambda: R.assert_full_positive_injection([changed], expected_status={control_id: T.Status.MATCH}, injection_count=0, expected_injection_count=1, label="miss"),
            "injection count 0 != expected 1",
        )
        other = H.by_id(R.STATE.seed_results, "DIALECT-sql.postgres-A")
        other_changed = copy.deepcopy(other); other_changed.notes = dict(other_changed.notes or {}); other_changed.notes["debug_marker"] = "other"
        R.expect_guard_error(
            "unrelated-case",
            lambda: T.assemble_full_injection(R.STATE.seed_results, [other_changed], R.STATE.inventory, expected_affected_ids={control_id}),
            "!= expected affected",
        )
        degraded = T.run_matrix_case(
            R.FixedSQLCompiler("SELECT 31 AS s", R.STATE.bin_path),
            "D0", T.DATA_D0, "CLOSED", T.T_BY_CODE["T01"], T.C_BY_CODE["C03"], "VIEW",
        )
        polluted = H.replace_results(copy.deepcopy(R.STATE.seed_results), [degraded])
        R.expect_guard_error(
            "polluted-control",
            lambda: T.validate_full_injection(
                polluted, [changed], R.STATE.inventory, R.STATE.obligations, R.STATE.baseline,
                expected_status={control_id: T.Status.MATCH}, expected_classification={control_id: "EXPECTED_MATCH"},
                expected_affected_ids={control_id},
            ),
            "control baseline is not green before injection",
        )
        repaired = R.mark_simulated([R.repair_matrix_case("D0", "OPEN", "T01", "C03", "VIEW")])[0]
        R.expect_guard_error(
            "repair-misclassified-as-positive",
            lambda: R.assert_full_positive_injection(
                [repaired], expected_status={repaired.case_id: T.Status.MATCH},
                expected_classification={repaired.case_id: "EXPECTED_MATCH"}, label="repair-as-positive",
            ),
            "baseline classifications differ",
        )
        broken_baseline = copy.deepcopy(R.STATE.baseline)
        broken_baseline["known_failures"] = []
        R.expect_guard_error(
            "baseline-infrastructure",
            lambda: T.validate_full_injection(
                R.STATE.seed_results, [changed], R.STATE.inventory, R.STATE.obligations, broken_baseline,
                expected_status={control_id: T.Status.MATCH}, expected_classification={control_id: "EXPECTED_MATCH"},
                expected_affected_ids={control_id},
            ),
            "control baseline is not green before injection",
        )
        missing_control = [r for r in R.STATE.seed_results if r.case_id != control_id]
        R.expect_guard_error(
            "coverage-missing",
            lambda: T.validate_full_injection(
                missing_control, [changed], R.STATE.inventory, R.STATE.obligations, R.STATE.baseline,
                expected_status={control_id: T.Status.MATCH}, expected_classification={control_id: "EXPECTED_MATCH"},
                expected_affected_ids={control_id},
            ),
            "control length != 801 inventory",
        )
        return "9 guard self-invalidations rejected with still-MATCH postgres/B control"
    run_id("RI-40", ri40)

    def ri41():
        raw = adapter._orig_compare(
            R.STATE.seed_results, R.STATE.baseline, R.STATE.inventory, R.STATE.obligations,
            check_inventory=True, upstream_available=False,
        )
        _check(raw["matched"] is False and raw["baseline_invalid"] is False, "raw control must expose authorized drift")
        _check(raw["known_failure_count"] == 81 and raw["expected_match_count"] == 552 and raw["unresolved_count"] == 13, "raw counts 81/552/13")
        _check(len(raw["drift_errors"]) == 155, f"raw drift={len(raw['drift_errors'])}")
        cls_counts = Counter(raw["classifications"].values())
        _check(
            cls_counts == {"EXPECTED_MATCH": 552, "CHANGED_FAILURE": 137, "KNOWN_FAILURE": 81, "NEW_FAILURE": 18, "UNRESOLVED": 13},
            f"raw classifications={dict(cls_counts)}",
        )
        ev, st = R.stats_for(R.STATE.seed_results, mode="baseline")
        cur, frozen, evs = st["current_results"], st["frozen_baseline"], st["evaluation"]
        _check(st["partial"] is False, "control must not be partial")
        _check(cur["total"] == 801, f"total={cur['total']}")
        _check(
            cur["by_status"] == {
                "MATCH": 552, "VALUE_MISMATCH": 62, "COLUMN_IDENTITY_MISMATCH": 19,
                "COMPILE_REJECTED": 155, "OPEN_QUESTION": 12, "NOT_RUN": 1,
            },
            f"by_status={cur['by_status']}",
        )
        _check(
            cur["by_defect_and_status"] == {
                "B03": {"COLUMN_IDENTITY_MISMATCH": 19, "VALUE_MISMATCH": 62},
                "UNSPECIFIED": {"COMPILE_REJECTED": 155},
            },
            f"by_defect_and_status={cur['by_defect_and_status']}",
        )
        _check(cur["by_defect_total"] == {"B03": 81, "UNSPECIFIED": 155}, f"defect totals={cur['by_defect_total']}")
        _check(frozen["available"] is True and frozen["total"] == 218, f"frozen total={frozen['total']}")
        _check(
            frozen["by_failure_kind"] == {"COLUMN_IDENTITY_MISMATCH": 48, "SHAPE_MISMATCH": 2, "VALUE_MISMATCH": 168},
            f"frozen by_kind={frozen['by_failure_kind']}",
        )
        _check(frozen["by_defect_total"] == {"B03": 204, "B04": 14}, f"frozen defect totals={frozen['by_defect_total']}")
        _check(sum(cur["by_status"].values()) == 801, "by_status sum")
        _check(sum(cur["by_defect_total"].values()) == 236, "current defect totals sum")
        _check(sum(frozen["by_failure_kind"].values()) == 218, "frozen kinds sum")
        _check(552 + 236 + 13 == 801, "MATCH + failures + unresolved != 801")
        _check(62 + 19 + 155 == 236, "failure cross-sums")
        _check(cur["real_total"] == 801 and cur["simulated_count"] == 0 and cur["real_by_status"] == cur["by_status"], "real/simulated separation")
        _check(
            evs["mode"] == "baseline" and evs["exit_code"] == 0
            and evs["baseline_matched"] is True and evs["baseline_invalid"] is False
            and evs["baseline_drift_count"] == 0 and evs["new_failures"] == []
            and evs["unexpected_passes"] == [] and evs["coverage_error_count"] == 0
            and evs["harness_error_count"] == 0,
            f"adapted control evaluation={evs}",
        )
        _check(evs["strict_violation_count"] == 236 and evs["allowed_unresolved_count"] == 13, f"strict={evs['strict_violation_count']} unresolved={evs['allowed_unresolved_count']}")
        _check(evs["known_failure_count"] == 218 and evs["expected_match_count"] == 552 and evs["unresolved_count"] == 13, "adapted counts")
        cov = st["coverage"]
        _check(cov["expected"] == 801 and cov["result_total"] == 801 and cov["unique_result_ids"] == 801 and cov["complete"] is True and cov["missing_ids"] == [] and cov["extra_ids"] == [] and cov["duplicate_ids"] == [] and cov["partial"] is False, f"coverage={cov}")
        _check(st["upstream"]["available"] is False, "upstream must be unavailable")
        _check(ev.exit_code == 0, f"adapted control exit={ev.exit_code}")
        return "raw 552/236/13 + 155 authorized drift; adapted control matched exit 0; frozen 218 distributions preserved; coverage complete"
    run_id("RI-41", ri41)

    def ri42():
        base = R.STATE.seed_results
        ev0, st0 = R.stats_for(base, mode="baseline")
        _check(st0["current_results"]["total"] == 801, "base stats not 801")
        seed_strict = st0["evaluation"]["strict_violation_count"]
        seed_defects = copy.deepcopy(st0["current_results"]["by_defect_and_status"])
        seed_defect_total = copy.deepcopy(st0["current_results"]["by_defect_total"])
        notes: list[str] = []

        # (1) MATCH -> VALUE_MISMATCH
        cid_match = "D0-CLOSED-T01-C03-VIEW"
        degraded = T.run_matrix_case(
            R.FixedSQLCompiler("SELECT 31 AS s", R.STATE.bin_path),
            "D0", T.DATA_D0, "CLOSED", T.T_BY_CODE["T01"], T.C_BY_CODE["C03"], "VIEW",
        )
        _check(H.by_id(base, cid_match).status is T.Status.MATCH, "mutation target not MATCH")
        _check(degraded.status is T.Status.VALUE_MISMATCH, f"degraded got {degraded.status}")
        mut = H.replace_results(copy.deepcopy(base), [degraded])
        ev, st = R.stats_for(mut, mode="baseline")
        cur, evs = st["current_results"], st["evaluation"]
        _check(cur["by_status"]["MATCH"] == 551 and cur["by_status"]["VALUE_MISMATCH"] == 63, f"new failure by_status={cur['by_status']}")
        _check(evs["new_failures"] == [cid_match], f"new_failures={evs['new_failures']}")
        _check(cid_match in evs["strict_violation_ids"] and evs["strict_violation_count"] == seed_strict + 1, "new failure strict violation accounting")
        _check(evs["baseline_drift_count"] == 1 and cid_match in evs["baseline_drift_errors"][0], f"drift={evs['baseline_drift_errors'][:2]}")
        _check(st["frozen_baseline"]["total"] == 218, "frozen baseline count changed by current mutation")
        notes.append("degrade MATCH -> VALUE_MISMATCH")

        # (2) known failure -> real simulated repair -> UNEXPECTED_PASS
        repaired = R.mark_simulated([R.repair_matrix_case("D0", "OPEN", "T01", "C03", "VIEW")])[0]
        _check(repaired.status is T.Status.MATCH, f"repair result not MATCH: {repaired.status}")
        seed_case = H.by_id(base, repaired.case_id)
        seed_status = seed_case.status.value
        mut = H.replace_results(copy.deepcopy(base), [repaired])
        ev, st = R.stats_for(mut, mode="baseline")
        cur, evs = st["current_results"], st["evaluation"]
        _check(evs["unexpected_passes"] == [repaired.case_id], f"unexpected_passes={evs['unexpected_passes']}")
        _check(cur["by_status"]["MATCH"] == 553 and cur["by_status"][seed_status] == st0["current_results"]["by_status"][seed_status] - 1, f"repair by_status={cur['by_status']}")
        _check(evs["baseline_drift_count"] == 1, f"repair drift={evs['baseline_drift_count']}")
        _check(st["frozen_baseline"]["total"] == 218, "frozen baseline overwritten by repair")
        _check(repaired.notes.get("simulated") is True, "repair not marked simulated")
        notes.append("known failure repair -> UNEXPECTED_PASS")

        # (3) known VALUE_MISMATCH -> SHAPE_MISMATCH category change
        shape_res = T.run_matrix_case(
            H.FixedSQLCompiler("SELECT 1 AS id, 100 AS amount, 2 AS extra"),
            "D0", T.DATA_D0, "OPEN", T.T_BY_CODE["T02"], T.C_BY_CODE["C01"], "VIEW",
        )
        _check(shape_res.status is T.Status.SHAPE_MISMATCH, f"category-change target got {shape_res.status}")
        _check(shape_res.case_id == "D0-OPEN-T02-C01-VIEW", f"unexpected category fixture {shape_res.case_id}")
        _check(H.by_id(base, shape_res.case_id).status is T.Status.VALUE_MISMATCH, "category fixture not VALUE_MISMATCH")
        mut = H.replace_results(copy.deepcopy(base), [shape_res])
        ev, st = R.stats_for(mut, mode="baseline")
        cur, evs = st["current_results"], st["evaluation"]
        _check(cur["by_status"]["VALUE_MISMATCH"] == 61 and cur["by_status"]["SHAPE_MISMATCH"] == 1, f"category by_status={cur['by_status']}")
        _check(evs["changed_failures"] == [shape_res.case_id] and evs["new_failures"] == [] and evs["baseline_drift_count"] == 1, f"category evaluation={evs}")
        _check(evs["strict_violation_count"] == seed_strict, "category change should keep strict count")
        _check(st["frozen_baseline"]["by_failure_kind"] == {"COLUMN_IDENTITY_MISMATCH": 48, "SHAPE_MISMATCH": 2, "VALUE_MISMATCH": 168}, "frozen distribution changed")
        notes.append("VALUE_MISMATCH -> SHAPE_MISMATCH")

        # (4) partial run
        ids = ["DIALECT-sql.postgres-B", "LINEAGE-T01"]
        inv = {cid: R.STATE.inventory[cid] for cid in ids}
        obl = {cid: R.STATE.obligations[cid] for cid in ids}
        partial_results = [copy.deepcopy(H.by_id(base, cid)) for cid in ids]
        evp = R.eval_partial(partial_results, ids, mode="strict")
        stp = T.build_run_statistics(partial_results, baseline=R.STATE.baseline, inventory_map=inv, obligations=obl, evaluation=evp, partial=True, upstream_available=False)
        _check(stp["partial"] is True and stp["coverage"]["partial"] is True, "partial flag missing")
        _check(stp["current_results"]["total"] == 2 and stp["coverage"]["expected"] == 2 and stp["coverage"]["result_total"] == 2 and stp["coverage"]["complete"] is True, f"partial coverage={stp['coverage']}")
        _check(stp["coverage"]["expected"] != len(R.STATE.inventory) and stp["current_results"]["total"] != 801, "partial must not present 801 totals")
        _check(stp["evaluation"]["mode"] == "strict" and stp["evaluation"]["baseline_matched"] is None, f"partial evaluation={stp['evaluation']}")
        _check(stp["frozen_baseline"]["total"] == 218, "frozen baseline missing in partial report")
        notes.append("partial run separation")

        # (5a) REQUIRED MATCH -> OPEN_QUESTION
        cid_req = "D0-CLOSED-T01-C03-VIEW"
        unres = copy.deepcopy(H.by_id(base, cid_req))
        unres.status = T.Status.OPEN_QUESTION
        unres.detail = "injected unresolved"
        unres.notes = dict(unres.notes or {})
        unres.notes["project_checks_executed"] = True
        mut = H.replace_results(copy.deepcopy(base), [unres])
        ev, st = R.stats_for(mut, mode="baseline")
        cur, evs = st["current_results"], st["evaluation"]
        _check(cur["by_status"]["OPEN_QUESTION"] == 13 and cur["by_status"]["MATCH"] == 551, f"unresolved by_status={cur['by_status']}")
        _check(evs["new_failures"] == [cid_req] and cid_req in evs["strict_violation_ids"] and evs["strict_violation_count"] == seed_strict + 1, f"required unresolved evaluation={evs}")
        _check(cur["by_defect_and_status"] == seed_defects, "OPEN_QUESTION polluted defect counts")
        notes.append("REQUIRED MATCH -> OPEN_QUESTION")

        # (5b) ADJUDICATION_PENDING loses evidence
        pending_id = "R01-OPEN-ALIAS-FIRST"
        pending_base = H.by_id(base, pending_id)
        _check(pending_base.status is T.Status.OPEN_QUESTION and R.STATE.obligations[pending_id] == T.OBLIGATION_ADJUDICATION_PENDING, "pending fixture precondition failed")
        illegal = copy.deepcopy(pending_base)
        illegal.notes = dict(illegal.notes or {})
        illegal.notes["project_checks_executed"] = False
        mut = H.replace_results(copy.deepcopy(base), [illegal])
        ev, st = R.stats_for(mut, mode="baseline")
        evs = st["evaluation"]
        _check(evs["allowed_unresolved_count"] == 12 and evs["strict_violation_count"] == seed_strict + 1, f"illegal unresolved evaluation={evs}")
        _check(pending_id in evs["new_failures"] and pending_id in evs["strict_violation_ids"], "pending id not flagged")
        notes.append("pending loses evidence -> illegal unresolved")

        # (6) missing and duplicate coverage
        cid_cov = "DIALECT-sql.postgres-B"
        missing = [copy.deepcopy(r) for r in base if r.case_id != cid_cov]
        evm = R.eval_full(missing)
        stm = T.build_run_statistics(missing, baseline=R.STATE.baseline, inventory_map=R.STATE.inventory, obligations=R.STATE.obligations, evaluation=evm, partial=False, upstream_available=False)
        _check(stm["coverage"]["missing_ids"] == [cid_cov] and stm["coverage"]["complete"] is False and stm["current_results"]["total"] == 800 and stm["evaluation"]["coverage_error_count"] >= 1 and any(cid_cov in e for e in stm["evaluation"]["coverage_errors"]), f"missing coverage={stm['coverage']} errors={stm['evaluation']['coverage_errors']}")
        duplicate = [copy.deepcopy(r) for r in base] + [copy.deepcopy(H.by_id(base, cid_cov))]
        evd = R.eval_full(duplicate)
        std = T.build_run_statistics(duplicate, baseline=R.STATE.baseline, inventory_map=R.STATE.inventory, obligations=R.STATE.obligations, evaluation=evd, partial=False, upstream_available=False)
        _check(std["coverage"]["duplicate_ids"] == [cid_cov] and std["coverage"]["complete"] is False and std["coverage"]["unique_result_ids"] == 801 and std["current_results"]["total"] == 802 and std["current_results"]["by_status"]["MATCH"] == 553 and std["evaluation"]["coverage_error_count"] >= 1, f"duplicate coverage={std['coverage']}")
        notes.append("coverage missing/duplicate")

        # (7) confirmed failure without defect -> UNSPECIFIED, not dropped
        cid_nod = "D0-OPEN-T02-C01-VIEW"
        nod = copy.deepcopy(H.by_id(base, cid_nod))
        nod.defect = None
        mut = H.replace_results(copy.deepcopy(base), [nod])
        ev, st = R.stats_for(mut, mode="baseline")
        cur = st["current_results"]
        _check(cur["by_defect_and_status"].get("UNSPECIFIED", {}).get("VALUE_MISMATCH", 0) >= 1, f"unspecified bucket missing: {cur['by_defect_and_status']}")
        _check(cur["by_defect_and_status"]["B03"]["VALUE_MISMATCH"] == seed_defects["B03"]["VALUE_MISMATCH"] - 1, f"defect redistribution wrong: {cur['by_defect_and_status']}")
        notes.append("defect-free confirmed failure -> UNSPECIFIED")

        # (8) frozen baseline mutation differs from current execution
        base_copy = copy.deepcopy(R.STATE.baseline)
        base_copy["known_failures"] = [e for e in base_copy["known_failures"] if e.get("case_id") != cid_nod]
        ev, st = R.stats_for(base, mode="baseline", baseline=base_copy)
        _check(st["frozen_baseline"]["total"] == 217 and st["frozen_baseline"]["by_defect_total"] == {"B03": 203, "B04": 14}, f"frozen mutation stats={st['frozen_baseline']}")
        _check(cid_nod in st["evaluation"]["new_failures"] and st["evaluation"]["baseline_drift_count"] == 1, "frozen/current divergence not classified")
        notes.append("frozen baseline mutation divergence")

        # Exclusions: unresolved/harness never counted as defects; simulated separated.
        open_with_defect = copy.deepcopy(pending_base)
        open_with_defect.defect = "B03"
        mut = H.replace_results(copy.deepcopy(base), [open_with_defect])
        ev, st = R.stats_for(mut, mode="baseline")
        _check(st["current_results"]["by_defect_and_status"] == seed_defects and st["current_results"]["by_defect_total"] == seed_defect_total, "OPEN_QUESTION with defect polluted defect counts")
        harness_bad = copy.deepcopy(H.by_id(base, cid_cov))
        harness_bad.status = T.Status.HARNESS_ERROR
        harness_bad.defect = "B03"
        harness_bad.detail = "injected harness failure"
        mut = H.replace_results(copy.deepcopy(base), [harness_bad])
        ev, st = R.stats_for(mut, mode="baseline")
        cur, evs = st["current_results"], st["evaluation"]
        _check(evs["harness_error_count"] == 1 and evs["harness_error_ids"] == [cid_cov] and cur["by_status"].get("HARNESS_ERROR") == 1, f"harness error not separated: {evs}")
        _check(cur["by_defect_and_status"] == seed_defects, "HARNESS_ERROR counted as defect")
        mut = H.replace_results(copy.deepcopy(base), [repaired])
        ev, st = R.stats_for(mut, mode="baseline")
        cur = st["current_results"]
        _check(cur["simulated_count"] == 1 and cur["simulated_case_ids"] == [repaired.case_id] and cur["real_total"] == 800 and cur["total"] == 801, f"simulated separation={cur['simulated_count']}/{cur['total']}")
        _check(cur["by_status"]["MATCH"] == 553 and cur["real_by_status"]["MATCH"] == 552, f"simulated status split wrong: {cur['real_by_status']} vs {cur['by_status']}")
        notes.append("exclusions + simulated separation")
        return "; ".join(notes)
    run_id("RI-42", ri42)

    def ri46():
        forms = [
            ("sql.mysql", "B", "SELECT id AS x, amount AS `X` FROM t"),
            ("sql.mssql", "B", 'SELECT id AS x, amount AS "X" FROM t'),
            ("sql.snowflake", "B", 'SELECT "id" AS "x", "amount" AS "X" FROM "t"'),
            ("sql.oracle", "B", 'SELECT "id" AS "x", "amount" AS "X" FROM "t"'),
            ("sql.sqlite", "B", 'SELECT "t"."id" AS "x", "t"."amount" AS "X" FROM "t"'),
        ]
        for target, probe, sql in forms:
            R.verify_probe(sql, probe, f"RI-46-{target}-{probe}", target=target)
        cols, rows, engine = R.sqlite_exec_probe('SELECT "t"."id" AS "x", "t"."amount" AS "X" FROM "t"', "B")
        _check(engine["status"] == "OK" and cols == ["x", "X"] and rows == [[1, 9], [2, 2], [3, 13], [4, 6]], f"sqlite quoted B execution mismatch: {engine} cols={cols} rows={rows}")
        split = _dialect_split_checks()
        # sqlite dialect A refusal is now the structured overwrite diagnostic.
        sqlite_a = H.by_id(R.STATE.seed_results, "DIALECT-sql.sqlite-A")
        _check(sqlite_a.status is T.Status.COMPILE_REJECTED and "error[schema_required_for_overwrite]" in sqlite_a.detail, "sqlite A structured diagnostic")
        return f"5 quoted dialect forms + sqlite B real execution OK; dialect split {split['match']} MATCH / {split['reject']} structured diagnostics"
    run_id("RI-46", ri46)

    def ri48():
        cases = [
            ("P01", "sql.mysql", "A", "SELECT id, amount * 2 AS amount, dept FROM t /* WHERE 1=0 LIMIT 1 UNION ALL */"),
            ("P02", "sql.mysql", "B", "SELECT id AS x, amount AS `X` FROM t /* legal comment */"),
            ("P03", "sql.postgres", "A", 'SELECT "A".*, "A".amount * 2 AS amount FROM t AS "A"'),
            ("P04", "sql.postgres", "A", 'SELECT A.id, A.amount * 2 AS amount, A.dept FROM t AS "a"'),
            ("P05", "sql.postgres", "A", 'SELECT "a".id, "a".amount * 2 AS amount, "a".dept FROM t AS A'),
            ("P06", "sql.postgres", "B", 'SELECT id AS x, amount AS "X" FROM t /* legal */'),
            ("P07", "sql.postgres", "A", "SELECT id, (amount * (2)) AS amount, dept FROM t"),
            ("P08", "sql.sqlite", "A", "SELECT id, amount * 2 AS amount, dept FROM t -- legal"),
            ("P09", "sql.sqlite", "A", "SELECT id, 2 * amount AS amount, dept FROM t"),
            ("P10", "sql.postgres", "A", 'SELECT "a".id, ("a".amount) * ((2)) AS amount, "a".dept FROM t AS "a" /* legal UNION LIMIT */'),
        ]
        verified = 0
        injected = []
        for label, target, probe, sql in cases:
            R.verify_probe(sql, probe, f"R2-RI48-{label}", target=target)
            # SQLite execution for sqlite probe A shapes (clean read-only execution).
            if target == "sql.sqlite":
                _, _, engine = R.sqlite_exec_probe(sql, "A")
                _check(engine["status"] in ("OK", "LEGACY_AMOUNT_SHADOW"), f"[{label}] sqlite engine={engine}")
            verified += 1
            seed_res = H.by_id(R.STATE.seed_results, f"DIALECT-{target}-{probe}")
            if seed_res.status is T.Status.MATCH:
                res, summary = R.run_dialect_positive_injection(target, probe, sql, label=f"R2-RI48-{label}")
                _check(res.status is T.Status.MATCH and summary["baseline_exit"] == 0 and summary["strict_added"] == [] and summary["strict_removed"] == [], f"[{label}] injection summary={summary}")
                injected.append(f"{label}:{target}/{probe}")
            else:
                _check(seed_res.status is T.Status.COMPILE_REJECTED and "error[schema_required_for_overwrite]" in seed_res.detail, f"[{label}] control not authorized diagnostic")
        return f"{verified} P01..P10 probes STRUCTURE_VERIFIED; full-801 positive injections on still-MATCH B controls ({', '.join(injected)}); A controls authorized diagnostics"
    run_id("RI-48", ri48)

    def ri50():
        variants = [
            ("P-N01", "A", "SELECT id, amount * 2 AS amount, dept\nFROM t /* outer /* inner */ */"),
            ("P-N02", "A", "SELECT id, amount * 2 AS amount, dept\nFROM t /* a /* b /* c */ */ */"),
            ("P-N03", "A", "SELECT id, amount * 2 AS amount, dept\nFROM t /* outer /* inner */ -- */"),
            ("P-N04", "A", "SELECT id, amount * 2 AS amount, dept\nFROM t /* outer /* WHERE 1=0 */ LIMIT 1 */"),
            ("P-N05", "A", "SELECT\n  id,\n  amount /* outer /* inner */ */ * 2 AS amount,\n  dept\nFROM t"),
            ("P-N06", "B", 'SELECT\n  id AS x,\n  amount AS "X"\nFROM t /* a /* b */ */'),
            ("P-N07", "A", "SELECT id, /* ordinary */ amount * 2 AS amount, dept FROM t -- line\n/* plain */"),
        ]
        for label, probe, sql in variants:
            R.verify_probe(sql, probe, f"R2-RI50-{label}", target="sql.postgres")
        # Full-801 positive injection on still-MATCH postgres/B; postgres/A is verified as structured diagnostic + shape.
        res, summary = R.run_dialect_positive_injection(
            "sql.postgres", "B", 'SELECT\n  id AS x,\n  amount AS "X"\nFROM t /* a /* b */ */',
            label="R2-RI50-P04",
        )
        _check(res.status is T.Status.MATCH and summary["baseline_exit"] == 0 and summary["strict_added"] == [] and summary["strict_removed"] == [], f"postgres/B injection summary={summary}")
        a_ctrl = H.by_id(R.STATE.seed_results, "DIALECT-sql.postgres-A")
        _check(a_ctrl.status is T.Status.COMPILE_REJECTED and "error[schema_required_for_overwrite]" in a_ctrl.detail, "postgres/A authorized diagnostic")
        return f"{len(variants)} postgres legal nested-comment shapes STRUCTURE_VERIFIED; full-801 positive injection re-run on postgres/B MATCH; A control authorized diagnostic"
    run_id("RI-50", ri50)

    def ri51():
        variants = [
            ("P-I01", "A", 'SELECT\n  " ".id,\n  " ".amount * 2 AS amount,\n  " ".dept\nFROM t AS " "'),
            ("P-I02", "B", 'SELECT\n  """".id AS x,\n  """".amount AS "X"\nFROM t AS """"'),
            ("P-I03", "A", 'SELECT\n  "a""b".id,\n  "a""b".amount * 2 AS amount,\n  "a""b".dept\nFROM t AS "a""b"'),
            ("P-I04", "A", 'SELECT\n  "Ab".id,\n  "Ab".amount * 2 AS amount,\n  "Ab".dept\nFROM t AS "Ab"'),
            ("P-I05", "A", 'SELECT\n  "/*name*/".id,\n  "/*name*/".amount * 2 AS amount,\n  "/*name*/".dept\nFROM t AS "/*name*/"'),
        ]
        for label, probe, sql in variants:
            R.verify_probe(sql, probe, f"R2-RI51-{label}", target="sql.postgres")
        str_tokens = T._tokenize_sql("SELECT '' FROM t", "sql.postgres")
        _check(str_tokens is not None and ("STRING", "''") in str_tokens, "empty string literal mis-lexed")
        _check(T._tokenize_sql('SELECT "" FROM t', "sql.postgres") is None, "postgres empty identifier must fail lexing")
        for literal, decoded in (('" "', " "), ('""""', '"'), ('"a""b"', 'a"b'), ('"/*name*/"', "/*name*/")):
            tokens = T._tokenize_sql(f"SELECT {literal} FROM t", "sql.postgres")
            _check(tokens is not None and ("IDENT_DQ", decoded) in tokens, f"literal {literal} not decoded to {decoded!r}")
        res, summary = R.run_dialect_positive_injection(
            "sql.postgres", "B", 'SELECT """".id AS x, """".amount AS "X" FROM t AS """"',
            label="R2-RI51-P06",
        )
        _check(res.status is T.Status.MATCH and summary["baseline_exit"] == 0 and summary["strict_added"] == [] and summary["strict_removed"] == [], f"postgres/B injection summary={summary}")
        a_ctrl = H.by_id(R.STATE.seed_results, "DIALECT-sql.postgres-A")
        _check(a_ctrl.status is T.Status.COMPILE_REJECTED and "error[schema_required_for_overwrite]" in a_ctrl.detail, "postgres/A authorized diagnostic")
        return f"{len(variants)} quoted identifier forms STRUCTURE_VERIFIED; token-kind separation preserved; postgres/B full injection MATCH; A structured diagnostic"
    run_id("RI-51", ri51)

    return results, extra


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--cli", default=str(CUR_CLI_DEFAULT))
    p.add_argument("--historical-cli", default=str(HIST_CLI_DEFAULT))
    p.add_argument("--b1a-report", default=str(CUR_B1A_DEFAULT))
    p.add_argument("--historical-b1a-report", default=str(HIST_B1A_DEFAULT))
    p.add_argument("--legacy-b1c-compat-report", default=str(LEGACY_B1D_B1C_DEFAULT))
    p.add_argument("--out", default=str(OUT_DEFAULT))
    p.add_argument(
        "--no-replacements", action="store_true",
        help="skip replacement verification (diagnostic draft only)",
    )
    args = p.parse_args(argv)
    started = time.time()
    cli = Path(args.cli)
    hist_cli = Path(args.historical_cli)
    out = Path(args.out)
    if not out.is_absolute():
        out = ROOT / out
    if out.name in PROTECTED_NAMES or not out.name.startswith("batch1d-r2-"):
        raise SystemExit(
            f"refusing to write obligations report to protected/non-R2 path: {out}"
        )

    errors: list[str] = []
    cur_cli_sha = sha256_file(cli) if cli.is_file() else None
    hist_cli_sha = sha256_file(hist_cli) if hist_cli.is_file() else None
    if cur_cli_sha is None:
        errors.append(f"current CLI missing: {cli}")
    if hist_cli_sha != HIST_CLI_SHA:
        errors.append(f"historical CLI sha={hist_cli_sha} expected={HIST_CLI_SHA}")

    frozen_baseline = json.loads(T.DEFAULT_BASELINE.read_text(encoding="utf-8"))
    b1a_path = Path(args.b1a_report)
    hist_b1a_path = Path(args.historical_b1a_report)
    cur_b1a = json.loads(b1a_path.read_text(encoding="utf-8"))
    hist_b1a = json.loads(hist_b1a_path.read_text(encoding="utf-8"))
    cur_results = load_results_from_report(cur_b1a)
    hist_results = load_results_from_report(hist_b1a)
    if cur_b1a.get("cli_sha256") != cur_cli_sha:
        errors.append(f"B1A report cli_sha256={cur_b1a.get('cli_sha256')} != current cli {cur_cli_sha}")
    if hist_b1a.get("cli_sha256") != HIST_CLI_SHA:
        errors.append(f"historical B1A report cli_sha256={hist_b1a.get('cli_sha256')} != {HIST_CLI_SHA}")

    drift_ids, specs, drift_errors = build_authorized_drift(frozen_baseline, cur_b1a)
    errors.extend(drift_errors)

    # ---- Historical candidate execution (legacy seed distribution) ----
    saved_h = H.CTX
    saved_state = {k: getattr(R.STATE, k) for k in R.STATE.__dict__}
    hist_seed: dict[str, Any] = {}
    hist_harness_records: list[dict[str, Any]] = []
    hist_repair_records: list[dict[str, Any]] = []
    try:
        hist_seed["harness"] = seed_harness(hist_cli, hist_results, frozen_baseline)
        hist_harness_records = run_tests_in_memory("harness")
        hist_seed["repair"] = seed_repair(hist_cli, hist_results, frozen_baseline)
        hist_repair_records = run_tests_in_memory("repair")
    finally:
        H.CTX = saved_h
        for k, v in saved_state.items():
            setattr(R.STATE, k, v)

    # ---- Current candidate execution with in-memory authorization ----
    cur_seed: dict[str, Any] = {}
    cur_harness_records: list[dict[str, Any]] = []
    cur_repair_records: list[dict[str, Any]] = []
    replacements: dict[str, dict[str, Any]] = {}
    adapter: Round2AuthorizationAdapter | None = None
    try:
        adapter = Round2AuthorizationAdapter(frozen_baseline, cur_results, specs)
        cur_seed["harness"] = seed_harness(cli, cur_results, frozen_baseline)
        cur_harness_records = run_tests_in_memory("harness")
        cur_seed["repair"] = seed_repair(cli, cur_results, frozen_baseline)
        cur_repair_records = run_tests_in_memory("repair")
        cur_seed["authorized_call_count"] = adapter.authorized_call_count
        if not args.no_replacements:
            replacements, _extra = compute_replacements(adapter)
    finally:
        if adapter is not None:
            adapter.restore()
        H.CTX = saved_h
        for k, v in saved_state.items():
            setattr(R.STATE, k, v)

    # ---- Per-ID obligation mapping ----
    hist_by = {
        "harness": {r["code"]: r for r in hist_harness_records},
        "repair": {r["code"]: r for r in hist_repair_records},
    }
    cur_by = {
        "harness": {r["code"]: r for r in cur_harness_records},
        "repair": {r["code"]: r for r in cur_repair_records},
    }
    entries: list[dict[str, Any]] = []
    for suite in ("harness", "repair"):
        for code, hrec in hist_by[suite].items():
            crec = cur_by[suite].get(code)
            if crec is None:
                crec = {"status": "MISSING", "error": "current suite did not produce this ID"}
            hist_pass = hrec["status"] == "PASS"
            cur_pass = crec["status"] == "PASS"
            rep = replacements.get(code)
            if cur_pass:
                disposition = "current_direct_pass"
            elif rep and rep.get("ok") is True:
                disposition = "replacement_covered"
            elif rep and rep.get("ok") is False:
                disposition = "unexpected_failure"
            else:
                disposition = "uncovered"
            entries.append({
                "suite": "FI" if suite == "harness" else "RI",
                "kind": suite,
                "code": code,
                "title": hrec.get("title") or crec.get("title"),
                "historical_actual_pass": hist_pass,
                "historical_detail": hrec.get("detail"),
                "historical_error": hrec.get("error"),
                "current_direct_pass": cur_pass,
                "current_detail": crec.get("detail"),
                "current_error": crec.get("error"),
                "current_disposition": disposition,
                "replacement": rep,
            })
    counts_by_suite: dict[str, dict[str, int]] = {}
    for suite in ("harness", "repair"):
        rows = [e for e in entries if e["kind"] == suite]
        counts_by_suite[suite] = {
            "total": len(rows),
            "historical_actual_pass": sum(1 for e in rows if e["historical_actual_pass"]),
            "current_direct_pass": sum(1 for e in rows if e["current_direct_pass"]),
            "current_replacement_covered": sum(1 for e in rows if e["current_disposition"] == "replacement_covered"),
            "current_uncovered": sum(1 for e in rows if e["current_disposition"] == "uncovered"),
            "unexpected_failure": sum(1 for e in rows if e["current_disposition"] == "unexpected_failure"),
        }
    total_counts = {
        k: sum(c[k] for c in counts_by_suite.values())
        for k in ("total", "historical_actual_pass", "current_direct_pass", "current_replacement_covered", "current_uncovered", "unexpected_failure")
    }
    mapping_ok = (
        counts_by_suite["harness"]["total"] == 67
        and counts_by_suite["repair"]["total"] == 51
        and counts_by_suite["harness"]["historical_actual_pass"] == 67
        and counts_by_suite["repair"]["historical_actual_pass"] == 51
        and total_counts["current_uncovered"] == 0
        and total_counts["unexpected_failure"] == 0
    )
    if not mapping_ok:
        errors.append(f"obligation mapping incomplete: {total_counts}")

    report: dict[str, Any] = {
        "schema_version": 1,
        "kind": "batch1d-round2-obligations",
        "cli": str(cli),
        "cli_sha256": cur_cli_sha,
        "historical_cli": str(hist_cli),
        "historical_cli_sha256": hist_cli_sha,
        "frozen_baseline": {
            "path": str(T.DEFAULT_BASELINE),
            "sha256": sha256_file(T.DEFAULT_BASELINE),
        },
        "inputs": {
            "current_b1a_report": {"path": str(b1a_path), "sha256": sha256_file(b1a_path)},
            "historical_b1a_report": {"path": str(hist_b1a_path), "sha256": sha256_file(hist_b1a_path)},
        },
        "legacy_batch1d_b1c_compat_report": legacy_report_info(Path(args.legacy_b1c_compat_report)),
        "authorized_transition_model": {
            "total": len(specs),
            "transitions": dict(Counter(s["transition"] for s in specs.values())),
            "transition_ids": {
                tr: sorted(cid for cid, s in specs.items() if s["transition"] == tr)
                for tr in sorted({s["transition"] for s in specs.values()})
            },
        },
        "seed_setup": {"historical": hist_seed, "current": cur_seed},
        "raw_runs": {
            "historical": {"harness": hist_harness_records, "repair": hist_repair_records},
            "current": {"harness": cur_harness_records, "repair": cur_repair_records},
        },
        "obligation_mapping": {
            "entries": entries,
            "counts_by_suite": counts_by_suite,
            "counts_total": total_counts,
            "mapping_ok": mapping_ok,
            "applied": not args.no_replacements,
        },
        "preflight_errors": errors,
    }
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n", encoding="utf-8", newline="\n")
    print(json.dumps({
        "ok": not errors,
        "errors": errors,
        "historical_harness_pass": sum(1 for r in hist_harness_records if r["status"] == "PASS"),
        "historical_repair_pass": sum(1 for r in hist_repair_records if r["status"] == "PASS"),
        "current_harness_pass": sum(1 for r in cur_harness_records if r["status"] == "PASS"),
        "current_repair_pass": sum(1 for r in cur_repair_records if r["status"] == "PASS"),
        "mapping_counts": total_counts,
        "replacement_failures": {
            k: v.get("error") for k, v in replacements.items() if not v.get("ok")
        },
    }, ensure_ascii=False, indent=2))
    print(f"report written: {out} ({round(time.time() - started, 1)}s)")
    return 0 if not errors else 1


if __name__ == "__main__":
    raise SystemExit(main())
