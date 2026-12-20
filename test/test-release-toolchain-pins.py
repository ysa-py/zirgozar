#!/usr/bin/env python3
"""Guard the release workflow against floating Go toolchain selectors."""
from pathlib import Path
import re
import sys

workflow = Path(".github/workflows/release.yml").read_text(encoding="utf-8")
versions = re.findall(r"^\s*go-version:\s*['\"]?([^'\"#\s]+)", workflow, re.M)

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

print("PASS: all three setup-go selectors are exact patch versions (1.26.12 x2, 1.22.10 x1)")
