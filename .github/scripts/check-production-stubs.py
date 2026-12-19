#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-or-later
"""Reject test-only fake/stub markers in actual package payloads, including binaries."""
from __future__ import annotations
import re
import sys
from pathlib import Path

PATTERNS = [
    (b"mock/stub/fake implementation marker", re.compile(
        rb"(?i)(?<![A-Za-z0-9_])(?:mock|stub|fake)(?![A-Za-z0-9_])")),
    (b"test-only runtime flag", re.compile(
        rb"(?i)(?:--mock(?:=|\\b)|--stub(?:=|\\b)|--fake(?:=|\\b)|"
        rb"\\b(?:MOCK|STUB|FAKE)_MODE\\b|\\b(?:MOCK|STUB|FAKE)_SUCCESS\\b)")),
    (b"unfinished implementation marker", re.compile(
        rb"(?i)(?:TODO!|unimplemented!|not implemented)")),
    (b"hard-coded success marker", re.compile(
        rb"(?i)(?:hardcoded success|hard-coded success|fake success|mock success|"
        rb"stub success|always returns success|return\\s+[\\\"']success[\\\"'])")),
]

def scan(roots: list[Path]) -> list[str]:
    problems = []
    visited = 0
    for root in roots:
        if not root.exists() or not root.is_dir():
            problems.append(f"{root}: payload directory is missing")
            continue
        for path in sorted(root.rglob("*")):
            if path.is_symlink() or not path.is_file():
                continue
            visited += 1
            try:
                content = path.read_bytes()
            except OSError as exc:
                problems.append(f"{path}: cannot read payload file: {exc}")
                continue
            for label, pattern in PATTERNS:
                match = pattern.search(content)
                if match:
                    sample = match.group(0)[:48].decode("ascii", errors="replace")
                    problems.append(f"{path}: detected {label.decode()}: {sample!r}")
    if visited == 0:
        problems.append("no regular payload files were scanned")
    return problems

def main(argv: list[str]) -> int:
    if len(argv) < 2:
        print("usage: check-production-stubs.py PACKAGE_ROOT [PACKAGE_ROOT ...]", file=sys.stderr)
        return 2
    roots = [Path(arg) for arg in argv[1:]]
    problems = scan(roots)
    if problems:
        for problem in problems:
            print(f"FAIL: {problem}", file=sys.stderr)
        return 1
    print(f"PASS: scanned production package payloads and binaries ({len(roots)} roots)")
    return 0

if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
