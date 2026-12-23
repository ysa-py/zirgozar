#!/usr/bin/env python3
"""Guard pinned Go toolchains and non-duplicating release workflow triggers."""
import re
import sys
from pathlib import Path

workflow = Path(".github/workflows/release.yml").read_text(encoding="utf-8")
versions = re.findall(r"^\s*go-version:\s*['\"]?([^'\"#\s]+)", workflow, re.MULTILINE)

if not versions:
    print("FAIL: no setup-go version selectors found")
    sys.exit(1)
if any(not re.fullmatch(r"\d+\.\d+\.\d+", version) for version in versions):
    print(f"FAIL: Go selectors must be exact patch versions, got: {versions}")
    sys.exit(1)
if versions.count("1.26.12") != 2:
    print(f"FAIL: expected both general release jobs pinned to Go 1.26.12, got: {versions}")
    sys.exit(1)
if versions.count("1.22.10") != 1:
    print(f"FAIL: the Psiphon ARM TLS compatibility toolchain must remain Go 1.22.10, got: {versions}")
    sys.exit(1)

# Keep the expensive package matrix single-fired for feature branches with a PR.
# Feature-branch pushes are validated by pull_request; the push matrix is
# reserved for master and release tags. workflow_dispatch remains available.
def event_body(event: str) -> str:
    on_match = re.search(r"(?ms)^on:\n(.*?)(?=^permissions:)", workflow)
    if not on_match:
        raise SystemExit("FAIL: workflow has no top-level on: block")
    body = on_match.group(1)
    match = re.search(
        rf"(?ms)^  {re.escape(event)}:\n(.*?)(?=^  [A-Za-z0-9_-]+:|\Z)",
        body,
    )
    if not match:
        raise SystemExit(f"FAIL: missing {event} trigger")
    return match.group(1)


def inline_list(body: str, key: str, event: str) -> list[str]:
    match = re.search(rf"(?m)^    {re.escape(key)}:\s*\[([^\]]*)\]\s*$", body)
    if not match:
        raise SystemExit(f"FAIL: {event}.{key} must be an explicit inline list")
    return [item.strip().strip("'\"") for item in match.group(1).split(",") if item.strip()]


push = event_body("push")
pull_request = event_body("pull_request")
try:
    push_branches = inline_list(push, "branches", "push")
    push_tags = inline_list(push, "tags", "push")
    pr_branches = inline_list(pull_request, "branches", "pull_request")
except SystemExit as error:
    print(error)
    sys.exit(1)

if push_branches != ["master"]:
    print(f"FAIL: release push branches must be ['master'], got: {push_branches}")
    sys.exit(1)
if push_tags != ["v*"]:
    print(f"FAIL: release push tags must remain ['v*'], got: {push_tags}")
    sys.exit(1)
if pr_branches != ["master"]:
    print(f"FAIL: pull_request must target master only, got: {pr_branches}")
    sys.exit(1)
if not re.search(r"(?m)^  workflow_dispatch:\s*$", workflow):
    print("FAIL: workflow_dispatch trigger must remain enabled")
    sys.exit(1)

concurrency_group = re.search(r"(?m)^  group:\s*(.+)$", workflow)
expected_group = "group: ${{ github.workflow }}-${{ github.ref }}-${{ github.event_name == 'workflow_dispatch' && github.run_id || 'auto' }}"
if not concurrency_group or concurrency_group.group(1).strip() != expected_group.removeprefix("group: "):
    print("FAIL: concurrency must coalesce revisions per ref and isolate manual runs by run_id")
    sys.exit(1)
if "${{ github.sha }}" in concurrency_group.group(1):
    print("FAIL: commit SHA must not split concurrency groups for the same PR/ref")
    sys.exit(1)

print("PASS: exact Go toolchains and master/PR/tag/manual triggers and per-ref concurrency verified")
