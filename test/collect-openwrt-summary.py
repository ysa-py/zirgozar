#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-or-later
"""Extract the verbatim guest summary from a marked QEMU serial log."""
from __future__ import annotations
import sys
from pathlib import Path

def extract(log_text: str, start_marker: str, end_marker: str) -> str:
    if not start_marker or not end_marker or start_marker == end_marker:
        raise ValueError("invalid summary markers")
    if log_text.count(start_marker) != 1 or log_text.count(end_marker) != 1:
        raise ValueError("QEMU log must contain exactly one summary marker pair")
    _, remainder = log_text.split(start_marker, 1)
    summary, _ = remainder.split(end_marker, 1)
    if not summary.startswith("\n") and not summary.startswith("\r"):
        raise ValueError("summary marker is not followed by a line break")
    lines = summary.replace("\r\n", "\n").replace("\r", "\n").splitlines()
    if lines and not lines[0].strip(): lines.pop(0)
    if lines and not lines[-1].strip(): lines.pop()
    if not lines:
        raise ValueError("guest summary is empty")
    terminal = [line for line in lines if line in ("RESULT: PASS", "RESULT: FAIL")]
    if len(terminal) != 1 or lines[-1] != terminal[0]:
        raise ValueError("summary must contain exactly one terminal RESULT line")
    if terminal[0] == "RESULT: PASS":
        if any(line.startswith("FAIL:") for line in lines):
            raise ValueError("summary contains FAIL but terminal RESULT is PASS")
        if not any(line.startswith("PASS: booted official OpenWrt ") for line in lines):
            raise ValueError("summary lacks OpenWrt boot PASS")
        if not any(line.startswith("PASS:") and "install" in line.lower() for line in lines):
            raise ValueError("summary lacks package installation PASS")
    return "\n".join(lines) + "\n"

def main(argv: list[str]) -> int:
    if len(argv) != 5:
        print("usage: collect-openwrt-summary.py LOG START END OUTPUT", file=sys.stderr)
        return 2
    log_file, start, end, output = argv[1:]
    try:
        value = extract(Path(log_file).read_text(errors="replace"), start, end)
        Path(output).write_text(value)
    except (OSError, ValueError) as exc:
        Path(output).write_text(f"FAIL: summary extraction failed: {exc}\nRESULT: FAIL\n")
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1
    return 0

if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
