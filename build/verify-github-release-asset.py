#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-or-later
"""Verify a downloaded GitHub release asset against GitHub's SHA-256 digest."""

from __future__ import annotations

import hashlib
import hmac
import json
import os
import re
import sys
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path


class VerificationError(Exception):
    pass


def release_digest(owner_repo: str, tag: str, asset_name: str) -> str:
    if not re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", owner_repo):
        raise VerificationError("invalid GitHub repository identifier")
    if not re.fullmatch(r"[A-Za-z0-9_.+-]+", tag):
        raise VerificationError("invalid release tag")
    if not asset_name or "/" in asset_name or "\\" in asset_name:
        raise VerificationError("invalid release asset name")

    url = (
        "https://api.github.com/repos/"
        + owner_repo
        + "/releases/tags/"
        + urllib.parse.quote(tag, safe="")
    )
    headers = {
        "Accept": "application/vnd.github+json",
        "X-GitHub-Api-Version": "2022-11-28",
        "User-Agent": "zirgozar-release-integrity-check",
    }
    token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN")
    if token:
        headers["Authorization"] = "Bearer " + token

    request = urllib.request.Request(url, headers=headers)
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            metadata = json.load(response)
    except (OSError, urllib.error.URLError, json.JSONDecodeError) as exc:
        raise VerificationError("could not retrieve release asset metadata from GitHub") from exc

    if metadata.get("tag_name") != tag:
        raise VerificationError("GitHub release metadata did not match the requested tag")
    assets = [item for item in metadata.get("assets", []) if item.get("name") == asset_name]
    if len(assets) != 1:
        raise VerificationError("release metadata did not contain exactly one matching asset")
    digest = assets[0].get("digest")
    match = re.fullmatch(r"sha256:([0-9a-f]{64})", digest or "")
    if not match:
        raise VerificationError("GitHub release asset does not publish a SHA-256 digest")
    return match.group(1)


def file_digest(path: Path) -> str:
    hasher = hashlib.sha256()
    try:
        with path.open("rb") as source:
            for chunk in iter(lambda: source.read(1024 * 1024), b""):
                hasher.update(chunk)
    except OSError as exc:
        raise VerificationError("could not read downloaded release asset") from exc
    return hasher.hexdigest()


def verify_file(path: Path, expected_digest: str) -> bool:
    if not re.fullmatch(r"[0-9a-f]{64}", expected_digest):
        raise VerificationError("invalid expected SHA-256 digest")
    return hmac.compare_digest(file_digest(path), expected_digest)


def main(argv: list[str]) -> int:
    if len(argv) != 5:
        print(
            "usage: verify-github-release-asset.py OWNER/REPO TAG ASSET FILE",
            file=sys.stderr,
        )
        return 2
    _, owner_repo, tag, asset_name, file_name = argv
    try:
        expected = release_digest(owner_repo, tag, asset_name)
        path = Path(file_name)
        actual = file_digest(path)
        if not hmac.compare_digest(actual, expected):
            raise VerificationError(
                f"SHA-256 mismatch for {owner_repo}@{tag}/{asset_name}: "
                f"expected {expected}, got {actual}"
            )
    except VerificationError as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1
    print(f"PASS: {owner_repo}@{tag}/{asset_name} SHA-256 {actual}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
