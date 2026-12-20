#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-or-later
"""Regression tests for the warning ratchet; no shell execution required."""
import importlib.util
from pathlib import Path

path = Path(__file__).resolve().parents[1] / "build/check-shell-warnings.py"
spec = importlib.util.spec_from_file_location("warning_policy", path)
policy = importlib.util.module_from_spec(spec)
spec.loader.exec_module(policy)

def finding(**changes):
    return dict(file="example.sh", level="warning", code=2086, message="Quote expansion",
                source_line="echo $value", line=4, column=6) | changes

assert policy.shell_type("example", b"#!/bin/sh\n") == "sh"
assert policy.shell_type("example", b"#!/usr/bin/env bash\n") == "bash"
assert policy.shell_type("example.sh", b"# comment\n") == "sh"
assert policy.shell_type("example", b"#!/usr/bin/awk -f\n") is None
runtime = "package/zirgozar/files/"
assert policy.target_shell_type(runtime + "zgz-test", b"#!/bin/sh\n") == "busybox"
assert policy.shell_type(runtime + "zgz-common.sh", b"#!/bin/sh\n") is None
assert policy.target_shell_type(runtime + "zgz-common.sh", b"#!/bin/sh\n") == "busybox"
assert policy.target_shell_type(runtime + "zirgozar.init", b"#!/bin/sh /etc/rc.common\n") == "busybox"
assert policy.target_shell_type(runtime + "zgz-parse", b"#!/usr/bin/awk -f\n") is None
assert policy.target_shell_type(runtime + "helper", b"#!/usr/bin/env bash\n") is None
assert policy.target_shell_type("test/example.sh", b"#!/bin/sh\n") is None
assert policy.target_shell_type("build/example.sh", b"#!/bin/sh\n") is None
# The separate target scan does not change the original portability scope.
assert policy.shell_type(runtime + "zirgozar.init", b"#!/bin/sh /etc/rc.common\n") is None
old = finding()
moved = finding(line=10)
assert policy.classify([moved], [old]) == ([], [moved])
assert policy.classify([old, moved], [old]) == ([moved], [old])
assert policy.classify([], [old]) == ([], [])
for changed in (finding(source_line="cat $value"), finding(file="other.sh"),
                finding(code=2034), finding(message="Different warning")):
    assert policy.classify([changed], [old]) == ([changed], [])
error = finding(level="error")
assert policy.classify([error], [error]) == ([error], [])
other = finding(code=3043, message="local is undefined", source_line="local x")
assert policy.classify([old, other], policy.merge_previous([[old], [other]])) == ([], [old, other])
assert policy.classify([old, old], policy.merge_previous([[old], [old]])) == ([old], [old])
assert policy.merge_previous([]) == []
zero = "0" * 40
real = "be52e0399f8680e5312a6322dfd7b3cd634b864c"
assert policy.parse_bases(zero) == [policy.INITIAL_BASE]
assert policy.parse_bases("") == [policy.INITIAL_BASE]
assert policy.parse_bases(None) == [policy.INITIAL_BASE]
# Regression: CI run on a branch-creating push passed "<zeros>,<parent>".
assert policy.parse_bases(zero + "," + real) == [real]
assert policy.parse_bases(real + "," + zero + "," + real) == [real]
assert policy.parse_bases(" " + real + " , ,") == [real]
print("Warning policy: multiple baselines, movement, duplicates, edited source and unconditional error rejection passed")
