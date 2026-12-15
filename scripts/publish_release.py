#!/usr/bin/env python3
"""Fail-closed GitHub Release draft stager & read-only verifier with tag-protection
ruleset enforcement, immutable pre-existing release/draft refusal, ZERO automatic
release deletion, ZERO unguarded automatic publication, order-independent workflow-run
manual approval verification, and run-bound staged asset manifest SHA-256 verification.

Design invariants:
  - ZERO automatic `DELETE` requests: GitHub's delete-release API has no atomic
    `draft=true` precondition and Immutable Releases permits deleting releases; this
    script never calls `DELETE` on any release or draft.
  - ZERO automatic `PATCH draft=false` requests: GitHub's update-release API has no
    documented atomic precondition binding publication to an asset-set snapshot or
    tag-to-SHA check. Therefore this script stops at a verified private draft (`draft=true`),
    emits a run-bound asset manifest (`repo`, `run_id`, `tag`, `expected_sha`,
    `draft_release_id`, exact per-asset `size` + `sha256`), and provides a read-only
    `verify-draft` gate so the maintainer publishes the verified draft manually in
    GitHub (where Immutable Releases locks the tag and assets upon publication).
  - Pre-existing releases OR drafts for `<tag>` always fail closed without mutation.
  - `verify-draft` strictly requires a valid 64-hex `expected_manifest_sha256` on BOTH
    the CLI and Python function entry points (rejecting `None`, empty, malformed, or
    mismatched digests).
"""

from __future__ import annotations

import argparse
import fnmatch
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile
from typing import Any, Protocol
import urllib.parse


MANIFEST_KIND = "moonprql_staged_release_manifest"
SHA256_HEX_RE = re.compile(r"\A[0-9a-f]{64}\Z")


class ReleaseBackend(Protocol):
    """Read + private-draft-staging backend. Intentionally omits both `delete_release`
    and `publish_draft_release` so automation can NEVER delete a release or issue an
    unguarded `PATCH draft=false` publication."""

    def list_rulesets(self, repo: str) -> list[dict[str, Any]]: ...
    def get_ruleset(self, repo: str, ruleset_id: int) -> dict[str, Any]: ...
    def list_run_approvals(self, repo: str, run_id: int) -> list[dict[str, Any]]: ...
    def resolve_remote_tag_sha(self, repo: str, tag: str) -> str | None: ...
    def list_releases_for_tag(self, repo: str, tag: str) -> list[dict[str, Any]]: ...
    def get_release(self, repo: str, release_id: int) -> dict[str, Any]: ...
    def list_release_assets(self, repo: str, release_id: int) -> list[dict[str, Any]]: ...
    def download_release_asset(self, repo: str, asset_id: int) -> bytes: ...
    def create_draft_release(
        self, repo: str, tag: str, target_sha: str, title: str, notes: str
    ) -> dict[str, Any]: ...
    def upload_asset(self, repo: str, release_id: int, asset_path: Path) -> None: ...


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def validate_sha256_hex(value: Any, *, label: str = "expected_manifest_sha256") -> str:
    if not isinstance(value, str) or SHA256_HEX_RE.fullmatch(value) is None:
        raise RuntimeError(
            f"{label} must be a non-empty 64-character lowercase hexadecimal SHA-256 digest, "
            f"got {value!r}; refusing to proceed."
        )
    return value


def _ref_matches_ruleset_conditions(full_ref: str, conditions: dict[str, Any]) -> bool:
    ref_cond = conditions.get("ref_name") if isinstance(conditions, dict) else None
    if not isinstance(ref_cond, dict):
        return False
    includes = ref_cond.get("include") or []
    excludes = ref_cond.get("exclude") or []
    if not isinstance(includes, list) or not isinstance(excludes, list):
        return False

    def matches(patterns: list[Any]) -> bool:
        for pat in patterns:
            if not isinstance(pat, str):
                continue
            if pat == "~ALL" or fnmatch.fnmatchcase(full_ref, pat):
                return True
        return False

    return matches(includes) and not matches(excludes)


def verify_tag_protection_ruleset(
    backend: ReleaseBackend,
    repo: str,
    tag: str,
) -> dict[str, Any]:
    """Verify active GitHub Tag Ruleset(s) protect `refs/tags/<tag>` against both
    `update` and `deletion`, rejecting non-empty `bypass_actors` whenever returned."""
    full_ref = f"refs/tags/{tag}"
    summaries = backend.list_rulesets(repo)
    covered_rules: set[str] = set()
    matched_names: list[str] = []
    bypass_checked = False
    bypass_unobservable = False

    for summary in summaries:
        if summary.get("target") != "tag" or summary.get("enforcement") != "active":
            continue
        rid = summary.get("id")
        if not isinstance(rid, int):
            continue
        detail = backend.get_ruleset(repo, rid)
        if detail.get("target") != "tag" or detail.get("enforcement") != "active":
            continue
        if not _ref_matches_ruleset_conditions(full_ref, detail.get("conditions") or {}):
            continue

        rule_types = {
            r.get("type")
            for r in (detail.get("rules") or [])
            if isinstance(r, dict) and isinstance(r.get("type"), str)
        }
        relevant = rule_types & {"update", "deletion"}
        if not relevant:
            continue

        if "bypass_actors" in detail and detail["bypass_actors"] is not None:
            bypass_actors = detail["bypass_actors"]
            if not isinstance(bypass_actors, list) or len(bypass_actors) > 0:
                raise RuntimeError(
                    f"Tag ruleset {detail.get('name')!r} (id={rid}) protecting {full_ref} "
                    f"allows bypass_actors={bypass_actors!r}; release tag rulesets must have zero bypass actors."
                )
            bypass_checked = True
        else:
            bypass_unobservable = True

        covered_rules.update(relevant)
        matched_names.append(str(detail.get("name") or rid))

    missing = sorted({"update", "deletion"} - covered_rules)
    if missing:
        raise RuntimeError(
            f"Repository {repo} lacks active tag protection ruleset covering {full_ref} "
            f"for required rule(s): {missing}. Configure GitHub Settings -> Rulesets -> "
            f"New tag ruleset targeting 'refs/tags/v*' with 'Restrict updates' and "
            f"'Restrict deletions' enabled (and zero bypass actors), and enable Immutable Releases."
        )

    all_bypass_verified_empty = bypass_checked and not bypass_unobservable
    return {
        "ref": full_ref,
        "rulesets": matched_names,
        "covered_rules": sorted(covered_rules),
        "bypass_actors_verified_empty": all_bypass_verified_empty,
        "bypass_actors_unobservable_by_token": bypass_unobservable,
    }


def verify_manual_run_approval(
    backend: ReleaseBackend,
    repo: str,
    run_id: int | None,
    approval_environment: str | None,
) -> dict[str, Any]:
    """Order-independent, unambiguous approval verification for THIS workflow run and
    environment:
      - Rejects if ANY review entry targeting `approval_environment` has `state != "approved"`
        (regardless of array order).
      - Requires EVERY `"approved"` entry targeting `approval_environment` to carry a
        non-empty `user.login` on the SAME record.
      - Requires at least one valid `"approved"` entry.
    """
    if run_id is None or not approval_environment:
        raise RuntimeError(
            "Tag ruleset `bypass_actors` was omitted by the GitHub API and no workflow run "
            "approval context (--run-id and --approval-environment) was provided; refusing verification."
        )
    approvals = backend.list_run_approvals(repo, run_id)
    env_entries: list[dict[str, Any]] = []
    for item in approvals:
        if not isinstance(item, dict):
            continue
        envs = item.get("environments") or []
        env_names = {
            e.get("name") for e in envs if isinstance(e, dict) and isinstance(e.get("name"), str)
        }
        if approval_environment in env_names:
            env_entries.append(item)

    if not env_entries:
        raise RuntimeError(
            f"No approval reviews found for workflow run {run_id} in environment "
            f"{approval_environment!r}; configure Required Reviewers on GitHub Environment "
            f"{approval_environment!r} and approve this run."
        )

    approvers: list[str] = []
    for idx, entry in enumerate(env_entries):
        state = entry.get("state")
        if state != "approved":
            raise RuntimeError(
                f"Ambiguous or non-approved review history for workflow run {run_id} in "
                f"environment {approval_environment!r}: entry #{idx} has state={state!r}; "
                f"refusing when any non-approved review exists."
            )
        user = entry.get("user")
        login = user.get("login") if isinstance(user, dict) else None
        if not isinstance(login, str) or not login.strip():
            raise RuntimeError(
                f"Approved review entry #{idx} for workflow run {run_id} in environment "
                f"{approval_environment!r} is missing a valid reviewer user.login; refusing."
            )
        approvers.append(login.strip())

    return {
        "run_id": run_id,
        "environment": approval_environment,
        "approvers": sorted(set(approvers)),
    }


def _assert_tag_sha(
    backend: ReleaseBackend,
    repo: str,
    tag: str,
    expected_sha: str,
    checkpoint: str,
) -> None:
    actual = backend.resolve_remote_tag_sha(repo, tag)
    if actual is None:
        raise RuntimeError(
            f"[{checkpoint}] Remote tag refs/tags/{tag} does not exist on {repo}; aborting."
        )
    if actual != expected_sha:
        raise RuntimeError(
            f"[{checkpoint}] Remote tag refs/tags/{tag} points to {actual}, expected verified SHA "
            f"{expected_sha}; aborting."
        )


def build_staged_manifest(
    *,
    repo: str,
    run_id: int | None,
    tag: str,
    expected_sha: str,
    draft_release_id: int,
    assets: list[Path],
) -> dict[str, Any]:
    asset_map: dict[str, dict[str, Any]] = {}
    for asset in sorted(assets, key=lambda p: p.name):
        if asset.name in asset_map:
            raise RuntimeError(f"Duplicate local release asset name: {asset.name!r}")
        raw = asset.read_bytes()
        asset_map[asset.name] = {
            "sha256": sha256_bytes(raw),
            "size": len(raw),
        }
    return {
        "kind": MANIFEST_KIND,
        "repo": repo,
        "run_id": run_id,
        "tag": tag,
        "expected_sha": expected_sha,
        "draft_release_id": draft_release_id,
        "assets": asset_map,
    }


def verify_remote_draft_assets(
    backend: ReleaseBackend,
    *,
    repo: str,
    draft_id: int,
    expected_assets: dict[str, dict[str, Any]],
) -> None:
    """Verify remote draft release contains the EXACT asset name set, byte sizes,
    and SHA-256 digests recorded in the run-bound staged manifest."""
    if not expected_assets:
        raise RuntimeError("Staged manifest contains zero expected assets; aborting.")
    remote_assets = backend.list_release_assets(repo, draft_id)
    remote_by_name: dict[str, dict[str, Any]] = {}
    for item in remote_assets:
        name = item.get("name")
        if not isinstance(name, str) or not name:
            raise RuntimeError(f"Remote draft {draft_id} contains asset with invalid name: {item!r}")
        if name in remote_by_name:
            raise RuntimeError(f"Remote draft {draft_id} contains duplicate asset name: {name!r}")
        remote_by_name[name] = item

    expected_names = set(expected_assets.keys())
    actual_names = set(remote_by_name.keys())
    missing = sorted(expected_names - actual_names)
    extra = sorted(actual_names - expected_names)
    if missing or extra:
        raise RuntimeError(
            f"Remote draft {draft_id} asset inventory mismatch: missing={missing}, extra={extra}; aborting."
        )

    for name in sorted(expected_names):
        exp = expected_assets[name]
        exp_sha = validate_sha256_hex(exp.get("sha256"), label=f"manifest.assets[{name!r}].sha256")
        exp_size = exp.get("size")
        if not isinstance(exp_size, int) or exp_size < 0:
            raise RuntimeError(f"Invalid manifest size for asset {name!r}: {exp!r}")
        rem = remote_by_name[name]
        rem_id = rem.get("id")
        rem_size = rem.get("size")
        if not isinstance(rem_id, int):
            raise RuntimeError(f"Remote asset {name!r} on draft {draft_id} missing numeric id: {rem!r}")
        if rem_size != exp_size:
            raise RuntimeError(
                f"Remote asset {name!r} size mismatch on draft {draft_id}: "
                f"remote={rem_size} != expected={exp_size}; aborting."
            )
        raw = backend.download_release_asset(repo, rem_id)
        if len(raw) != exp_size:
            raise RuntimeError(
                f"Downloaded asset {name!r} byte length mismatch on draft {draft_id}: "
                f"got {len(raw)} != expected {exp_size}; aborting."
            )
        actual_sha = sha256_bytes(raw)
        if actual_sha != exp_sha:
            raise RuntimeError(
                f"Remote asset {name!r} SHA-256 mismatch on draft {draft_id}: "
                f"got {actual_sha} != expected {exp_sha}; aborting."
            )


def stage_verified_draft_release(
    backend: ReleaseBackend,
    *,
    repo: str,
    tag: str,
    expected_sha: str,
    title: str,
    notes: str,
    assets: list[Path],
    run_id: int | None = None,
    manifest_out: Path | None = None,
    require_tag_protection: bool = True,
) -> dict[str, Any]:
    """Stage all verified release archives into a private GitHub draft release and stop
    at draft state (never calling `DELETE` or unguarded `PATCH draft=false`)."""
    if not assets:
        raise RuntimeError("Refusing to stage release with zero assets.")

    ruleset_info: dict[str, Any] | None = None
    if require_tag_protection:
        ruleset_info = verify_tag_protection_ruleset(backend, repo, tag)
        print(f"[release-guard] Tag ruleset verified: {ruleset_info}", flush=True)

    # Checkpoint 1: verify tag SHA before inspecting releases or creating a draft.
    _assert_tag_sha(backend, repo, tag, expected_sha, "checkpoint-1-pre-draft")

    existing = backend.list_releases_for_tag(repo, tag)
    if existing:
        summary = ", ".join(
            f"id={r.get('id')} (draft={bool(r.get('draft', False))})" for r in existing
        )
        raise RuntimeError(
            f"Immutable release policy: release(s) for {tag} already exist on {repo} "
            f"[{summary}]; refusing to overwrite, clobber, or delete pre-existing "
            f"releases/drafts. Inspect remote release state manually before retrying."
        )

    draft = backend.create_draft_release(repo, tag, expected_sha, title, notes)
    draft_id = int(draft["id"])
    print(f"[release-guard] Created private draft release id={draft_id} for {tag}", flush=True)

    try:
        _assert_tag_sha(backend, repo, tag, expected_sha, "checkpoint-1b-pre-upload")

        manifest = build_staged_manifest(
            repo=repo,
            run_id=run_id,
            tag=tag,
            expected_sha=expected_sha,
            draft_release_id=draft_id,
            assets=assets,
        )
        for asset in sorted(assets, key=lambda p: p.name):
            backend.upload_asset(repo, draft_id, asset)

        verify_remote_draft_assets(
            backend, repo=repo, draft_id=draft_id, expected_assets=manifest["assets"]
        )
        _assert_tag_sha(backend, repo, tag, expected_sha, "checkpoint-2-post-upload")
    except Exception as exc:
        raise RuntimeError(
            f"{exc} (workflow aborted without publishing or deleting; inspect remote release "
            f"id={draft_id} state manually)"
        ) from exc

    manifest_bytes = (json.dumps(manifest, indent=2, sort_keys=True) + "\n").encode("utf-8")
    manifest_sha256 = sha256_bytes(manifest_bytes)
    if manifest_out is not None:
        manifest_out.parent.mkdir(parents=True, exist_ok=True)
        manifest_out.write_bytes(manifest_bytes)

    print(
        f"[release-guard] Staged private draft id={draft_id} verified "
        f"(manifest sha256={manifest_sha256}); stopping at draft for manual publication.",
        flush=True,
    )
    return {
        "ok": True,
        "published": False,
        "draft": True,
        "release_id": draft_id,
        "tag": tag,
        "expected_sha": expected_sha,
        "assets_uploaded": sorted(manifest["assets"].keys()),
        "manifest_sha256": manifest_sha256,
        "ruleset": ruleset_info,
    }


def verify_staged_approval_and_manifest(
    backend: ReleaseBackend,
    *,
    repo: str,
    tag: str,
    expected_sha: str,
    draft_id: int,
    run_id: int | None,
    approval_environment: str | None,
    manifest_path: Path,
    expected_manifest_sha256: str,
    require_tag_protection: bool = True,
) -> dict[str, Any]:
    """Read-only CI gate (`contents: read`, `actions: read`) verifying:
      1. Mandatory valid 64-hex `expected_manifest_sha256` and exact manifest bindings.
      2. Active tag protection ruleset (`update` + `deletion`).
      3. UNCONDITIONAL unambiguous manual approval for `(run_id, approval_environment)`
         (even when ruleset returns `bypass_actors == []`).
      4. Remote tag SHA still matches `expected_sha`.
    Does NOT fetch private draft endpoints that require push/`contents: write` access."""
    expected_digest = validate_sha256_hex(
        expected_manifest_sha256, label="expected_manifest_sha256"
    )
    if not manifest_path.is_file():
        raise RuntimeError(f"Staged release manifest file not found: {manifest_path}")
    raw_manifest = manifest_path.read_bytes()
    actual_manifest_sha = sha256_bytes(raw_manifest)
    if actual_manifest_sha != expected_digest:
        raise RuntimeError(
            f"Staged release manifest SHA-256 mismatch: got {actual_manifest_sha} != "
            f"expected {expected_digest}; aborting."
        )
    manifest = json.loads(raw_manifest.decode("utf-8"))
    if not isinstance(manifest, dict) or manifest.get("kind") != MANIFEST_KIND:
        raise RuntimeError(f"Invalid staged release manifest kind: {manifest!r}")
    bindings = {
        "repo": repo,
        "run_id": run_id,
        "tag": tag,
        "expected_sha": expected_sha,
        "draft_release_id": draft_id,
    }
    for k, exp_v in bindings.items():
        if manifest.get(k) != exp_v:
            raise RuntimeError(
                f"Staged release manifest binding mismatch on {k!r}: "
                f"manifest={manifest.get(k)!r} != expected={exp_v!r}; aborting."
            )
    expected_assets = manifest.get("assets")
    if not isinstance(expected_assets, dict) or not expected_assets:
        raise RuntimeError("Staged release manifest has empty or invalid `assets`; aborting.")
    for name, spec in expected_assets.items():
        if not isinstance(name, str) or not name or not isinstance(spec, dict):
            raise RuntimeError(f"Invalid manifest asset entry: {name!r} -> {spec!r}")
        validate_sha256_hex(spec.get("sha256"), label=f"manifest.assets[{name!r}].sha256")
        if not isinstance(spec.get("size"), int) or spec["size"] < 0:
            raise RuntimeError(f"Invalid manifest asset size for {name!r}: {spec!r}")

    ruleset_info: dict[str, Any] | None = None
    if require_tag_protection:
        ruleset_info = verify_tag_protection_ruleset(backend, repo, tag)
        print(f"[release-guard] Tag ruleset re-verified: {ruleset_info}", flush=True)

    # Unconditionally require explicit manual run approval regardless of ruleset bypass visibility.
    approval_info = verify_manual_run_approval(backend, repo, run_id, approval_environment)
    print(f"[release-guard] Manual run approval verified: {approval_info}", flush=True)

    _assert_tag_sha(backend, repo, tag, expected_sha, "checkpoint-2-verify-approval")

    return {
        "ok": True,
        "published": False,
        "approval_and_manifest_verified": True,
        "release_id": draft_id,
        "tag": tag,
        "expected_sha": expected_sha,
        "expected_assets": sorted(expected_assets.keys()),
        "manifest_sha256": actual_manifest_sha,
        "ruleset": ruleset_info,
        "approval": approval_info,
        "_expected_assets_map": expected_assets,
    }


def verify_staged_draft_release(
    backend: ReleaseBackend,
    *,
    repo: str,
    tag: str,
    expected_sha: str,
    draft_id: int,
    run_id: int | None,
    approval_environment: str | None,
    manifest_path: Path,
    expected_manifest_sha256: str,
    require_tag_protection: bool = True,
) -> dict[str, Any]:
    """Maintainer pre-publication verification gate (requires push/draft-read credentials).
    Runs `verify_staged_approval_and_manifest` (incl. unconditional manual approval and
    mandatory 64-hex manifest SHA-256) and then verifies remote draft `draft=true`,
    full remote asset set & SHA-256 digests, and fresh tag SHA. NEVER calls `DELETE` or
    `PATCH draft=false`."""
    base = verify_staged_approval_and_manifest(
        backend,
        repo=repo,
        tag=tag,
        expected_sha=expected_sha,
        draft_id=draft_id,
        run_id=run_id,
        approval_environment=approval_environment,
        manifest_path=manifest_path,
        expected_manifest_sha256=expected_manifest_sha256,
        require_tag_protection=require_tag_protection,
    )
    expected_assets = base["_expected_assets_map"]

    current = backend.get_release(repo, draft_id)
    if current.get("tag_name") != tag:
        raise RuntimeError(
            f"Staged release id={draft_id} targets tag {current.get('tag_name')!r}, expected {tag!r}"
        )
    if not bool(current.get("draft", False)):
        raise RuntimeError(
            f"Staged release id={draft_id} for {tag} is already published (draft=false); aborting."
        )

    try:
        verify_remote_draft_assets(
            backend, repo=repo, draft_id=draft_id, expected_assets=expected_assets
        )
        _assert_tag_sha(backend, repo, tag, expected_sha, "checkpoint-2-verify-draft")
    except Exception as exc:
        raise RuntimeError(
            f"{exc} (workflow aborted without publishing or deleting; inspect remote release "
            f"id={draft_id} state manually)"
        ) from exc

    return {
        "ok": True,
        "published": False,
        "ready_for_manual_publish": True,
        "release_id": draft_id,
        "tag": tag,
        "expected_sha": expected_sha,
        "draft": True,
        "assets_verified": sorted(expected_assets.keys()),
        "manifest_sha256": base["manifest_sha256"],
        "ruleset": base["ruleset"],
        "approval": base["approval"],
    }


class GhCliBackend:
    """Production GitHub CLI / git backend for verified-draft staging and read-only
    verification. Intentionally exposes NO `delete_release` and NO `publish_draft_release`."""

    def _gh_json(self, args: list[str]) -> Any:
        res = subprocess.run(["gh", *args], capture_output=True, text=True, check=False)
        if res.returncode != 0:
            raise RuntimeError(
                f"gh {' '.join(args)} failed (rc={res.returncode}): {res.stderr.strip() or res.stdout.strip()}"
            )
        return json.loads(res.stdout) if res.stdout.strip() else None

    def _gh_slurp_list(self, endpoint: str) -> list[dict[str, Any]]:
        pages = self._gh_json(["api", "--paginate", "--slurp", endpoint])
        out: list[dict[str, Any]] = []
        if isinstance(pages, list):
            for page in pages:
                if isinstance(page, list):
                    for item in page:
                        if isinstance(item, dict):
                            out.append(item)
                elif isinstance(page, dict):
                    out.append(page)
        return out

    def list_rulesets(self, repo: str) -> list[dict[str, Any]]:
        return self._gh_slurp_list(f"repos/{repo}/rulesets?includes_parents=true&per_page=100")

    def get_ruleset(self, repo: str, ruleset_id: int) -> dict[str, Any]:
        data = self._gh_json(["api", f"repos/{repo}/rulesets/{ruleset_id}?includes_parents=true"])
        return data if isinstance(data, dict) else {}

    def list_run_approvals(self, repo: str, run_id: int) -> list[dict[str, Any]]:
        return self._gh_slurp_list(f"repos/{repo}/actions/runs/{run_id}/approvals?per_page=100")

    def resolve_remote_tag_sha(self, repo: str, tag: str) -> str | None:
        quoted_tag = urllib.parse.quote(tag, safe="")
        ref_res = subprocess.run(
            ["gh", "api", f"repos/{repo}/git/ref/tags/{quoted_tag}"],
            capture_output=True,
            text=True,
            check=False,
        )
        if ref_res.returncode != 0:
            if "404" in ref_res.stderr or "Not Found" in ref_res.stderr:
                return None
            raise RuntimeError(f"Failed to query GitHub ref for tags/{tag}: {ref_res.stderr.strip()}")
        ref_obj = json.loads(ref_res.stdout).get("object", {})
        obj_type = ref_obj.get("type")
        obj_sha = ref_obj.get("sha")
        if obj_type == "tag" and isinstance(obj_sha, str):
            tag_obj = self._gh_json(["api", f"repos/{repo}/git/tags/{obj_sha}"])
            api_sha = tag_obj.get("object", {}).get("sha")
        elif obj_type == "commit" and isinstance(obj_sha, str):
            api_sha = obj_sha
        else:
            api_sha = None

        ls_res = subprocess.run(
            ["git", "ls-remote", "--tags", "origin", f"refs/tags/{tag}", f"refs/tags/{tag}^{{}}"],
            capture_output=True,
            text=True,
            check=False,
        )
        if ls_res.returncode != 0:
            raise RuntimeError(f"git ls-remote failed: {ls_res.stderr.strip()}")
        peeled_sha: str | None = None
        direct_sha: str | None = None
        for line in ls_res.stdout.splitlines():
            parts = line.split()
            if len(parts) < 2:
                continue
            if parts[1].endswith("^{}"):
                peeled_sha = parts[0]
            else:
                direct_sha = parts[0]
        git_sha = peeled_sha or direct_sha
        if api_sha != git_sha:
            raise RuntimeError(
                f"Tag SHA disagreement between GitHub API ({api_sha}) and git ls-remote ({git_sha}) for {tag}"
            )
        return api_sha

    def list_releases_for_tag(self, repo: str, tag: str) -> list[dict[str, Any]]:
        items = self._gh_slurp_list(f"repos/{repo}/releases?per_page=100")
        return [r for r in items if r.get("tag_name") == tag]

    def get_release(self, repo: str, release_id: int) -> dict[str, Any]:
        data = self._gh_json(["api", f"repos/{repo}/releases/{release_id}"])
        return data if isinstance(data, dict) else {}

    def list_release_assets(self, repo: str, release_id: int) -> list[dict[str, Any]]:
        return self._gh_slurp_list(f"repos/{repo}/releases/{release_id}/assets?per_page=100")

    def download_release_asset(self, repo: str, asset_id: int) -> bytes:
        res = subprocess.run(
            [
                "gh",
                "api",
                "-H",
                "Accept: application/octet-stream",
                f"repos/{repo}/releases/assets/{asset_id}",
            ],
            capture_output=True,
            check=False,
        )
        if res.returncode != 0:
            err_txt = res.stderr.decode("utf-8", errors="replace").strip()
            raise RuntimeError(f"Failed to download release asset id={asset_id}: {err_txt}")
        return res.stdout

    def create_draft_release(
        self, repo: str, tag: str, target_sha: str, title: str, notes: str
    ) -> dict[str, Any]:
        payload = json.dumps(
            {
                "tag_name": tag,
                "target_commitish": target_sha,
                "name": title,
                "body": notes,
                "draft": True,
                "prerelease": False,
            }
        )
        res = subprocess.run(
            ["gh", "api", "-X", "POST", f"repos/{repo}/releases", "--input", "-"],
            input=payload,
            capture_output=True,
            text=True,
            check=False,
        )
        if res.returncode != 0:
            raise RuntimeError(f"Failed to create draft release: {res.stderr.strip() or res.stdout.strip()}")
        return json.loads(res.stdout)

    def upload_asset(self, repo: str, release_id: int, asset_path: Path) -> None:
        quoted_name = urllib.parse.quote(asset_path.name, safe="")
        url = (
            f"https://uploads.github.com/repos/{repo}/releases/{release_id}/assets"
            f"?name={quoted_name}"
        )
        res = subprocess.run(
            [
                "gh",
                "api",
                "-X",
                "POST",
                url,
                "-H",
                "Content-Type: application/octet-stream",
                "--input",
                str(asset_path),
            ],
            capture_output=True,
            text=True,
            check=False,
        )
        if res.returncode != 0:
            raise RuntimeError(
                f"Failed to upload asset {asset_path.name} to draft release {release_id}: "
                f"{res.stderr.strip() or res.stdout.strip()}"
            )


def run_self_test() -> int:
    """In-memory deterministic tests verifying:
    - ZERO automatic `DELETE` and ZERO automatic `PATCH draft=false` methods/calls;
    - mandatory 64-hex `--manifest-sha256` on both CLI and Python API;
    - tag-SHA races, pre-existing release/draft refusal, ruleset checks,
      order-independent approval checks, remote asset tampering checks, and accurate
      abort diagnostics when external publication happens after GET."""

    assert not hasattr(GhCliBackend, "delete_release"), "GhCliBackend must NOT expose delete_release"
    assert not hasattr(GhCliBackend, "publish_draft_release"), (
        "GhCliBackend must NOT expose unguarded publish_draft_release"
    )

    class MockBackend:
        def __init__(
            self,
            *,
            tag_shas: list[str | None],
            rulesets: list[dict[str, Any]],
            existing_releases: list[dict[str, Any]] | None = None,
            existing_assets: dict[int, list[tuple[str, bytes]]] | None = None,
            run_approvals: list[dict[str, Any]] | None = None,
            publish_after_list_id: int | None = None,
            publish_after_get_id: int | None = None,
        ) -> None:
            self.tag_shas = list(tag_shas)
            self.rulesets = {r["id"]: r for r in rulesets}
            self.releases: dict[int, dict[str, Any]] = {
                r["id"]: dict(r) for r in (existing_releases or [])
            }
            self.run_approvals = list(run_approvals or [])
            self.publish_after_list_id = publish_after_list_id
            self.publish_after_get_id = publish_after_get_id
            self.next_id = 100
            self.next_asset_id = 500
            self.release_assets: dict[int, list[dict[str, Any]]] = {}
            self.asset_blobs: dict[int, bytes] = {}
            for rid, items in (existing_assets or {}).items():
                self.release_assets[rid] = []
                for name, blob in items:
                    aid = self.next_asset_id
                    self.next_asset_id += 1
                    self.release_assets[rid].append({"id": aid, "name": name, "size": len(blob)})
                    self.asset_blobs[aid] = blob
            self.uploaded: list[tuple[int, str]] = []
            self.deleted_ids: list[int] = []
            self.published_ids: list[int] = []
            self.approval_calls = 0
            self.draft_read_calls = 0

        def list_rulesets(self, repo: str) -> list[dict[str, Any]]:
            return [
                {"id": r["id"], "name": r["name"], "target": r["target"], "enforcement": r["enforcement"]}
                for r in self.rulesets.values()
            ]

        def get_ruleset(self, repo: str, ruleset_id: int) -> dict[str, Any]:
            return self.rulesets[ruleset_id]

        def list_run_approvals(self, repo: str, run_id: int) -> list[dict[str, Any]]:
            self.approval_calls += 1
            return list(self.run_approvals)

        def resolve_remote_tag_sha(self, repo: str, tag: str) -> str | None:
            if len(self.tag_shas) > 1:
                return self.tag_shas.pop(0)
            return self.tag_shas[0]

        def list_releases_for_tag(self, repo: str, tag: str) -> list[dict[str, Any]]:
            snapshot = [dict(r) for r in self.releases.values() if r.get("tag_name") == tag]
            if self.publish_after_list_id is not None and self.publish_after_list_id in self.releases:
                self.releases[self.publish_after_list_id]["draft"] = False
            return snapshot

        def get_release(self, repo: str, release_id: int) -> dict[str, Any]:
            self.draft_read_calls += 1
            snapshot = dict(self.releases[release_id])
            if self.publish_after_get_id == release_id and release_id in self.releases:
                self.releases[release_id]["draft"] = False
            return snapshot

        def list_release_assets(self, repo: str, release_id: int) -> list[dict[str, Any]]:
            self.draft_read_calls += 1
            return [dict(a) for a in self.release_assets.get(release_id, [])]

        def download_release_asset(self, repo: str, asset_id: int) -> bytes:
            self.draft_read_calls += 1
            return self.asset_blobs[asset_id]

        def create_draft_release(
            self, repo: str, tag: str, target_sha: str, title: str, notes: str
        ) -> dict[str, Any]:
            rid = self.next_id
            self.next_id += 1
            rec = {"id": rid, "tag_name": tag, "target_commitish": target_sha, "draft": True}
            self.releases[rid] = rec
            self.release_assets[rid] = []
            return dict(rec)

        def upload_asset(self, repo: str, release_id: int, asset_path: Path) -> None:
            blob = asset_path.read_bytes()
            aid = self.next_asset_id
            self.next_asset_id += 1
            self.release_assets.setdefault(release_id, []).append(
                {"id": aid, "name": asset_path.name, "size": len(blob)}
            )
            self.asset_blobs[aid] = blob
            self.uploaded.append((release_id, asset_path.name))

        def publish_draft_release(self, repo: str, release_id: int, target_sha: str) -> dict[str, Any]:
            self.published_ids.append(release_id)
            raise AssertionError("publish_release must NEVER invoke unguarded publish_draft_release!")

        def delete_release(self, repo: str, release_id: int) -> None:
            self.deleted_ids.append(release_id)
            raise AssertionError("publish_release must NEVER invoke delete_release automatically!")

    good_sha = "a" * 40
    moved_sha = "b" * 40
    good_ruleset = {
        "id": 1,
        "name": "Protect release tags",
        "target": "tag",
        "enforcement": "active",
        "bypass_actors": [],
        "conditions": {"ref_name": {"include": ["refs/tags/v*"], "exclude": []}},
        "rules": [{"type": "update"}, {"type": "deletion"}],
    }
    unobservable_bypass_ruleset = {
        "id": 2,
        "name": "Protect release tags (token view)",
        "target": "tag",
        "enforcement": "active",
        "conditions": {"ref_name": {"include": ["refs/tags/v*"], "exclude": []}},
        "rules": [{"type": "update"}, {"type": "deletion"}],
    }
    approved_review = {
        "state": "approved",
        "comment": "Verified zero bypass actors on v* tag ruleset",
        "environments": [{"name": "release-approval"}],
        "user": {"login": "YKDshaxing"},
    }
    rejected_review = {
        "state": "rejected",
        "environments": [{"name": "release-approval"}],
        "user": {"login": "YKDshaxing"},
    }
    approved_missing_user = {
        "state": "approved",
        "environments": [{"name": "release-approval"}],
        "user": {},
    }

    with tempfile.TemporaryDirectory(prefix="moonprql_pub_st_") as td:
        td_p = Path(td)
        asset1 = td_p / "SHA256SUMS"
        asset1.write_bytes(b"deadbeef  sample.tar.gz\n")
        asset2 = td_p / "moonprql-v0.3.0-linux-x86_64.tar.gz"
        asset2.write_bytes(b"ARCHIVE-BYTES-V030\n")
        assets = [asset1, asset2]
        manifest_file = td_p / "staged-manifest.json"

        # 1. Stage verified private draft -> stops at draft (ZERO publish, ZERO delete) + writes manifest
        b1 = MockBackend(tag_shas=[good_sha], rulesets=[good_ruleset])
        res1 = stage_verified_draft_release(
            b1, repo="YKDshaxing/moonprql", tag="v0.3.0", expected_sha=good_sha,
            title="MoonPRQL v0.3.0", notes="ok", assets=assets, run_id=999,
            manifest_out=manifest_file,
        )
        assert res1["ok"] and not res1["published"] and res1["draft"] and res1["release_id"] == 100
        assert not b1.published_ids and not b1.deleted_ids
        manifest_sha = res1["manifest_sha256"]
        assert sha256_file(manifest_file) == manifest_sha
        print("[self-test PASS] 1. stage-draft verifies assets & stops at private draft (ZERO publish/delete)")

        # 2. Tag moved before upload -> aborts, ZERO delete, ZERO publish
        b2 = MockBackend(tag_shas=[good_sha, moved_sha], rulesets=[good_ruleset])
        try:
            stage_verified_draft_release(
                b2, repo="YKDshaxing/moonprql", tag="v0.3.0", expected_sha=good_sha,
                title="MoonPRQL v0.3.0", notes="ok", assets=assets, run_id=999,
            )
            raise AssertionError("expected moved tag before upload to fail")
        except RuntimeError as exc:
            assert "checkpoint-1b-pre-upload" in str(exc) and "id=100" in str(exc)
        assert not b2.deleted_ids and not b2.published_ids and not b2.uploaded
        print("[self-test PASS] 2. tag moved before upload aborts with ZERO DELETE & ZERO publish")

        # 3. Tag moved or deleted after upload -> aborts, ZERO delete, ZERO publish
        for label, shas, sub in [
            ("moved", [good_sha, good_sha, moved_sha], "checkpoint-2-post-upload"),
            ("deleted", [good_sha, good_sha, None], "does not exist"),
        ]:
            b3 = MockBackend(tag_shas=shas, rulesets=[good_ruleset])
            try:
                stage_verified_draft_release(
                    b3, repo="YKDshaxing/moonprql", tag="v0.3.0", expected_sha=good_sha,
                    title="MoonPRQL v0.3.0", notes="ok", assets=assets, run_id=999,
                )
                raise AssertionError(f"expected {label} tag after upload to fail")
            except RuntimeError as exc:
                assert sub in str(exc) and "id=100" in str(exc)
            assert not b3.deleted_ids and not b3.published_ids
        print("[self-test PASS] 3. tag moved or deleted after upload aborts with ZERO DELETE & ZERO publish")

        # 4. Pre-existing published OR draft (incl. draft becoming published after list) -> aborts, ZERO delete
        b4a = MockBackend(
            tag_shas=[good_sha],
            rulesets=[good_ruleset],
            existing_releases=[{"id": 55, "tag_name": "v0.3.0", "draft": False}],
        )
        try:
            stage_verified_draft_release(
                b4a, repo="YKDshaxing/moonprql", tag="v0.3.0", expected_sha=good_sha,
                title="MoonPRQL v0.3.0", notes="ok", assets=assets,
            )
            raise AssertionError("expected refusal on existing published release")
        except RuntimeError as exc:
            assert "id=55" in str(exc)
        assert not b4a.deleted_ids and not b4a.published_ids

        b4b = MockBackend(
            tag_shas=[good_sha],
            rulesets=[good_ruleset],
            existing_releases=[{"id": 44, "tag_name": "v0.3.0", "draft": True}],
            publish_after_list_id=44,
        )
        try:
            stage_verified_draft_release(
                b4b, repo="YKDshaxing/moonprql", tag="v0.3.0", expected_sha=good_sha,
                title="MoonPRQL v0.3.0", notes="ok", assets=assets,
            )
            raise AssertionError("expected refusal on pre-existing draft")
        except RuntimeError as exc:
            assert "id=44" in str(exc)
        assert not b4b.deleted_ids and not b4b.published_ids and b4b.releases[44]["draft"] is False
        print("[self-test PASS] 4. pre-existing published or draft release aborts with ZERO DELETE")

        # 5. Tag ruleset enforcement: missing / partial / non-empty bypass_actors all fail closed
        for label, rs_list, err_sub in [
            ("missing", [], "lacks active tag protection ruleset"),
            ("partial", [dict(good_ruleset, rules=[{"type": "update"}])], "deletion"),
            (
                "bypass",
                [dict(good_ruleset, bypass_actors=[{"actor_id": 5, "actor_type": "RepositoryRole"}])],
                "bypass_actors",
            ),
        ]:
            bx = MockBackend(tag_shas=[good_sha], rulesets=rs_list)
            try:
                stage_verified_draft_release(
                    bx, repo="YKDshaxing/moonprql", tag="v0.3.0", expected_sha=good_sha,
                    title="MoonPRQL v0.3.0", notes="ok", assets=assets,
                )
                raise AssertionError(f"expected ruleset failure ({label})")
            except RuntimeError as exc:
                assert err_sub in str(exc), str(exc)
            assert not bx.published_ids and not bx.deleted_ids
        print("[self-test PASS] 5. missing / partial / bypass tag rulesets all fail closed")

        good_remote_assets = {
            100: [
                ("SHA256SUMS", asset1.read_bytes()),
                ("moonprql-v0.3.0-linux-x86_64.tar.gz", asset2.read_bytes()),
            ]
        }

        # 6. `verify_staged_draft_release` & `verify-approval` MUST reject None, empty,
        #    short, trailing-newline, and mismatched SHA-256 with exact error diagnostics!
        for bad_label, bad_sha, exp_sub in [
            ("None", None, "64-character lowercase hexadecimal"),
            ("empty", "", "64-character lowercase hexadecimal"),
            ("short", "deadbeef", "64-character lowercase hexadecimal"),
            ("trailing_newline", manifest_sha + "\n", "64-character lowercase hexadecimal"),
            ("mismatch", "0" * 64, "SHA-256 mismatch"),
        ]:
            b6 = MockBackend(
                tag_shas=[good_sha],
                rulesets=[unobservable_bypass_ruleset],
                existing_releases=[{"id": 100, "tag_name": "v0.3.0", "draft": True}],
                existing_assets=good_remote_assets,
                run_approvals=[approved_review],
            )
            try:
                verify_staged_draft_release(
                    b6, repo="YKDshaxing/moonprql", tag="v0.3.0", expected_sha=good_sha,
                    draft_id=100, run_id=999, approval_environment="release-approval",
                    manifest_path=manifest_file, expected_manifest_sha256=bad_sha,  # type: ignore[arg-type]
                )
                raise AssertionError(f"expected manifest sha failure ({bad_label})")
            except RuntimeError as exc:
                assert exp_sub in str(exc), f"{bad_label}: {exc}"
            assert not b6.published_ids and not b6.deleted_ids

        # CLI must refuse omitted, empty, AND trailing-newline `--manifest-sha256` with exact param error!
        for mode_arg in ("verify-approval", "verify-draft"):
            for cli_extra in ([], ["--manifest-sha256", ""], ["--manifest-sha256", manifest_sha + "\n"]):
                cli_res = subprocess.run(
                    [
                        sys.executable,
                        str(Path(__file__).resolve()),
                        "--mode",
                        mode_arg,
                        "--repo",
                        "YKDshaxing/moonprql",
                        "--tag",
                        "v0.3.0",
                        "--expected-sha",
                        good_sha,
                        "--draft-id",
                        "100",
                        "--run-id",
                        "999",
                        "--approval-environment",
                        "release-approval",
                        "--manifest-file",
                        str(manifest_file),
                        *cli_extra,
                    ],
                    capture_output=True,
                    text=True,
                    check=False,
                )
                assert cli_res.returncode == 2, f"CLI {mode_arg} {cli_extra!r} expected rc=2, got {cli_res.returncode}"
                assert "--manifest-sha256" in cli_res.stderr, cli_res.stderr
        print("[self-test PASS] 6. verify-approval & verify-draft strictly enforce fullmatch 64-hex manifest SHA-256")

        # 6b. Explicit empty bypass_actors + empty approvals MUST STILL FAIL (unconditional approval check!)
        b6b = MockBackend(
            tag_shas=[good_sha],
            rulesets=[good_ruleset],
            existing_releases=[{"id": 100, "tag_name": "v0.3.0", "draft": True}],
            existing_assets=good_remote_assets,
            run_approvals=[],
        )
        try:
            verify_staged_draft_release(
                b6b, repo="YKDshaxing/moonprql", tag="v0.3.0", expected_sha=good_sha,
                draft_id=100, run_id=999, approval_environment="release-approval",
                manifest_path=manifest_file, expected_manifest_sha256=manifest_sha,
            )
            raise AssertionError("expected missing approval to fail even when bypass_actors == []")
        except RuntimeError as exc:
            assert "No approval reviews found" in str(exc), str(exc)
        assert b6b.approval_calls == 1 and not b6b.published_ids and not b6b.deleted_ids
        print("[self-test PASS] 6b. verify-draft enforces approval even when ruleset returns bypass_actors=[]")

        # 6c. `verify_staged_approval_and_manifest` (CI read-only job) makes ZERO private draft API reads!
        b6c = MockBackend(
            tag_shas=[good_sha],
            rulesets=[unobservable_bypass_ruleset],
            existing_releases=[{"id": 100, "tag_name": "v0.3.0", "draft": True}],
            existing_assets=good_remote_assets,
            run_approvals=[approved_review],
        )
        res6c = verify_staged_approval_and_manifest(
            b6c, repo="YKDshaxing/moonprql", tag="v0.3.0", expected_sha=good_sha,
            draft_id=100, run_id=999, approval_environment="release-approval",
            manifest_path=manifest_file, expected_manifest_sha256=manifest_sha,
        )
        assert res6c["ok"] and res6c["approval_and_manifest_verified"] and not res6c["published"]
        assert b6c.approval_calls == 1 and b6c.draft_read_calls == 0
        print("[self-test PASS] 6c. verify-approval (contents: read) checks approval & manifest with 0 draft reads")

        # 7. Order-independent approval ambiguity checks: BOTH orders & missing reviewer login rejected
        for order_label, rev_list in [
            ("oldest-first [approved, rejected]", [approved_review, rejected_review]),
            ("newest-first [rejected, approved]", [rejected_review, approved_review]),
            ("approved missing reviewer login", [approved_missing_user]),
            ("mixed valid + missing-login approved", [approved_review, approved_missing_user]),
        ]:
            b7 = MockBackend(
                tag_shas=[good_sha],
                rulesets=[unobservable_bypass_ruleset],
                existing_releases=[{"id": 100, "tag_name": "v0.3.0", "draft": True}],
                existing_assets=good_remote_assets,
                run_approvals=rev_list,
            )
            try:
                verify_staged_draft_release(
                    b7, repo="YKDshaxing/moonprql", tag="v0.3.0", expected_sha=good_sha,
                    draft_id=100, run_id=999, approval_environment="release-approval",
                    manifest_path=manifest_file, expected_manifest_sha256=manifest_sha,
                )
                raise AssertionError(f"expected approval failure ({order_label})")
            except RuntimeError:
                pass
            assert not b7.published_ids and not b7.deleted_ids
        print("[self-test PASS] 7. approval checks reject both review orders & missing reviewer login")

        # 8. Remote draft asset tampering: empty, missing, extra, replaced content -> rejected!
        for label, mutated_assets, exp_sub in [
            ("empty assets", {100: []}, "missing="),
            ("missing 1 asset", {100: [("SHA256SUMS", asset1.read_bytes())]}, "missing="),
            (
                "extra unexpected asset",
                {
                    100: [
                        ("SHA256SUMS", asset1.read_bytes()),
                        ("moonprql-v0.3.0-linux-x86_64.tar.gz", asset2.read_bytes()),
                        ("injected.bin", b"evil"),
                    ]
                },
                "extra=",
            ),
            (
                "same-name replaced content (same size, different SHA-256)",
                {
                    100: [
                        ("SHA256SUMS", asset1.read_bytes()),
                        ("moonprql-v0.3.0-linux-x86_64.tar.gz", b"TAMPERED-BYTES-999\n"),
                    ]
                },
                "SHA-256 mismatch",
            ),
        ]:
            b8 = MockBackend(
                tag_shas=[good_sha],
                rulesets=[unobservable_bypass_ruleset],
                existing_releases=[{"id": 100, "tag_name": "v0.3.0", "draft": True}],
                existing_assets=mutated_assets,
                run_approvals=[approved_review],
            )
            try:
                verify_staged_draft_release(
                    b8, repo="YKDshaxing/moonprql", tag="v0.3.0", expected_sha=good_sha,
                    draft_id=100, run_id=999, approval_environment="release-approval",
                    manifest_path=manifest_file, expected_manifest_sha256=manifest_sha,
                )
                raise AssertionError(f"expected tamper failure ({label})")
            except RuntimeError as exc:
                assert exp_sub in str(exc), f"{label}: {exc}"
            assert not b8.published_ids and not b8.deleted_ids
        print("[self-test PASS] 8. empty / missing / extra / tampered remote draft assets all rejected")

        # 9. Draft published right after GET + tag drift -> accurate diagnostic (does NOT claim still unpublished!)
        b9 = MockBackend(
            tag_shas=[good_sha, moved_sha],
            rulesets=[unobservable_bypass_ruleset],
            existing_releases=[{"id": 100, "tag_name": "v0.3.0", "draft": True}],
            existing_assets=good_remote_assets,
            run_approvals=[approved_review],
            publish_after_get_id=100,
        )
        try:
            verify_staged_draft_release(
                b9, repo="YKDshaxing/moonprql", tag="v0.3.0", expected_sha=good_sha,
                draft_id=100, run_id=999, approval_environment="release-approval",
                manifest_path=manifest_file, expected_manifest_sha256=manifest_sha,
            )
            raise AssertionError("expected tag drift to abort")
        except RuntimeError as exc:
            msg = str(exc)
            assert "checkpoint-2-verify-draft" in msg and "id=100" in msg, msg
            assert "inspect remote release id=100 state manually" in msg, msg
            assert "remains unpublished" not in msg, msg
        assert not b9.published_ids and not b9.deleted_ids and b9.releases[100]["draft"] is False
        print("[self-test PASS] 9. post-GET external publish + tag drift emits accurate diagnostic & ZERO DELETE")

        # 10. Read-only `verify_staged_draft_release` passes with verified approval + assets (ZERO auto-publish!)
        b10 = MockBackend(
            tag_shas=[good_sha],
            rulesets=[unobservable_bypass_ruleset],
            existing_releases=[{"id": 100, "tag_name": "v0.3.0", "draft": True}],
            existing_assets=good_remote_assets,
            run_approvals=[approved_review],
        )
        res10 = verify_staged_draft_release(
            b10, repo="YKDshaxing/moonprql", tag="v0.3.0", expected_sha=good_sha,
            draft_id=100, run_id=999, approval_environment="release-approval",
            manifest_path=manifest_file, expected_manifest_sha256=manifest_sha,
        )
        assert res10["ok"] and res10["ready_for_manual_publish"] and not res10["published"] and res10["draft"]
        assert not b10.published_ids and not b10.deleted_ids
        assert res10["approval"]["approvers"] == ["YKDshaxing"]
        print("[self-test PASS] 10. verify-draft confirms readiness for manual publication (ZERO auto-publish)")

    print("ALL PUBLISH_RELEASE SELF-TESTS PASSED (12 scenarios, 0 DELETE & 0 auto-publish policy verified)!")
    return 0


def _write_github_outputs(path: Path | None, values: dict[str, str]) -> None:
    if path is None:
        return
    with path.open("a", encoding="utf-8", newline="\n") as f:
        for k, v in values.items():
            f.write(f"{k}={v}\n")


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Fail-closed verified-draft GitHub Release stager & read-only verifier for MoonPRQL."
    )
    parser.add_argument(
        "--mode",
        choices=("stage-draft", "verify-approval", "verify-draft"),
        default="stage-draft",
        help="stage-draft (CI staging), verify-approval (CI read-only approval+manifest gate), or verify-draft (maintainer draft+asset check).",
    )
    parser.add_argument("--repo", default=None, help="GitHub owner/repo (e.g. YKDshaxing/moonprql)")
    parser.add_argument("--tag", default=None, help="Release tag name (e.g. v0.3.0)")
    parser.add_argument("--expected-sha", default=None, help="Verified commit SHA from CI")
    parser.add_argument("--title", default=None, help="Release title (stage-draft)")
    parser.add_argument("--notes-file", type=Path, default=None, help="Markdown release notes file (stage-draft)")
    parser.add_argument("--assets-dir", type=Path, default=None, help="Directory of verified assets (stage-draft)")
    parser.add_argument("--draft-id", type=int, default=None, help="Staged draft release ID")
    parser.add_argument("--run-id", type=int, default=None, help="GitHub Actions workflow run ID")
    parser.add_argument(
        "--approval-environment",
        default=None,
        help="GitHub Environment name requiring manual approval.",
    )
    parser.add_argument("--manifest-out", type=Path, default=None, help="Output path for staged manifest JSON")
    parser.add_argument("--manifest-file", type=Path, default=None, help="Input staged manifest JSON")
    parser.add_argument(
        "--manifest-sha256",
        default=None,
        help="Mandatory 64-hex SHA-256 of staged manifest JSON (verify-approval / verify-draft).",
    )
    parser.add_argument("--github-output", type=Path, default=None, help="Path to GITHUB_OUTPUT file")
    parser.add_argument(
        "--skip-tag-protection-check",
        action="store_true",
        help="Disable active tag-ruleset check (not used in official release.yml).",
    )
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()

    if args.self_test:
        return run_self_test()

    for req_name in ("repo", "tag", "expected_sha"):
        if getattr(args, req_name) is None:
            parser.error(f"--{req_name.replace('_', '-')} is required")

    backend = GhCliBackend()
    if args.mode in ("verify-approval", "verify-draft"):
        if args.draft_id is None:
            parser.error(f"--draft-id is required for --mode {args.mode}")
        if args.manifest_file is None:
            parser.error(f"--manifest-file is required for --mode {args.mode}")
        try:
            validate_sha256_hex(args.manifest_sha256, label="--manifest-sha256")
        except RuntimeError as exc:
            parser.error(str(exc))
        fn = verify_staged_approval_and_manifest if args.mode == "verify-approval" else verify_staged_draft_release
        result = fn(
            backend,
            repo=args.repo,
            tag=args.tag,
            expected_sha=args.expected_sha,
            draft_id=args.draft_id,
            run_id=args.run_id,
            approval_environment=args.approval_environment,
            manifest_path=args.manifest_file,
            expected_manifest_sha256=args.manifest_sha256,
            require_tag_protection=not args.skip_tag_protection_check,
        )
        result.pop("_expected_assets_map", None)
    else:
        for req_name in ("notes_file", "assets_dir"):
            if getattr(args, req_name) is None:
                parser.error(f"--{req_name.replace('_', '-')} is required for --mode stage-draft")
        assets = sorted(p for p in args.assets_dir.iterdir() if p.is_file())
        title = args.title or f"MoonPRQL {args.tag}"
        notes = args.notes_file.read_text(encoding="utf-8")
        result = stage_verified_draft_release(
            backend,
            repo=args.repo,
            tag=args.tag,
            expected_sha=args.expected_sha,
            title=title,
            notes=notes,
            assets=assets,
            run_id=args.run_id,
            manifest_out=args.manifest_out,
            require_tag_protection=not args.skip_tag_protection_check,
        )

    _write_github_outputs(
        args.github_output,
        {
            "published": "false",
            "draft_release_id": str(result.get("release_id", "")),
            "manifest_sha256": str(result.get("manifest_sha256", "")),
        },
    )
    print(json.dumps(result, indent=2), flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
