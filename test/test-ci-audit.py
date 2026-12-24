#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-or-later
"""Regression test for .github/scripts/ci_audit.py using a stub `gh`.

Proves that: a clean test-only run PASSES; an explicitly requested release that
the gate BLOCKED is reported once as BLOCKED and does not raise a second error;
a genuinely failed mandatory job still FAILS; and an unexplained skip FAILS.
"""
import json
import os
import re
import subprocess
import sys
import tempfile

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), '..')
with open(os.path.join(ROOT, '.github/workflows/release.yml')) as _wf_fh:
    wf = _wf_fh.read()
archs = sorted(set(re.findall(r'^\s+openwrt_arch:\s*(\S+)', wf, re.MULTILINE)))
assert archs, 'no architecture matrix found'

def job(name, conclusion='success', steps=None):
    return {'name': name, 'conclusion': conclusion, 'status': 'completed', 'steps': steps or []}

QEMU_STEPS = [
    'Boot OpenWrt 25.12.6 in System QEMU and install the x86_64 APK',
    'Upload OpenWrt 25.12.6 acceptance evidence',
    'Boot OpenWrt 24.10.8 in System QEMU and install the x86_64 IPK',
    'Upload OpenWrt 24.10.8 acceptance evidence',
]

def jobs(**over):
    base = {'test': 'success', 'live-smoke': 'success', 'release-gate': 'success',
            'release': 'skipped', 'security / source-security': 'success'}
    base.update({k.replace('_', '-') if k in ('release_gate', 'live_smoke') else k: v for k, v in over.items()})
    out = [job(n, c) for n, c in base.items()]
    for arch in archs:
        qemu_conclusion = 'success' if arch == 'x86_64' else 'skipped'
        out.append(job(f'build ({arch}, {arch})', steps=[
            {'name': name, 'conclusion': qemu_conclusion} for name in QEMU_STEPS
        ]))
    out.append(job('ci-summary', 'in_progress'))
    return out

def run(job_list, gate):
    d = tempfile.mkdtemp()
    gh = os.path.join(d, 'gh')
    data = os.path.join(d, 'jobs.jsonl')
    with open(data, 'w') as _d_fh:
        _d_fh.write('\n'.join(json.dumps(j) for j in job_list) + '\n')
    with open(gh, 'w') as _g_fh:
        _g_fh.write(f'#!/bin/sh\ncat "{data}"\n')
    os.chmod(gh, 0o755)
    env = dict(os.environ, PATH=d + os.pathsep + os.environ['PATH'], REPO='x/y', RUN_ID='1',
               GATE_STATUS=gate, SELF_JOB='ci-summary', GITHUB_STEP_SUMMARY=os.devnull)
    p = subprocess.run([sys.executable, '.github/scripts/ci_audit.py'], cwd=ROOT, env=env, capture_output=True, text=True, check=False)
    return p.returncode, p.stdout + p.stderr

passed = failed = 0
def check(cond, label):
    global passed, failed
    if cond: passed += 1; print('  ok   - ' + label)
    else: failed += 1; print('  FAIL - ' + label)

rc, out = run(jobs(), 'RELEASE NOT REQUESTED')
check(rc == 0 and '**PASSED**' in out, 'test-only run: PASSED')
expected_conditional_skips = (len(archs) - 1) * len(QEMU_STEPS)
check(out.count('legitimate: x86_64-only OpenWrt System-QEMU acceptance and evidence') == expected_conditional_skips,
      'both QEMU boots and both evidence uploads are explained skips on every non-x86_64 build')

x86_skip = jobs()
for item in x86_skip:
    if item['name'] == 'build (x86_64, x86_64)':
        item['steps'][0]['conclusion'] = 'skipped'
rc, out = run(x86_skip, 'RELEASE NOT REQUESTED')
check(rc != 0 and 'build (x86_64, x86_64)' in out and 'UNEXPECTED' in out,
      'skipping the mandatory x86_64 QEMU gate still FAILS')

x86_failure = jobs()
for item in x86_failure:
    if item['name'] == 'build (x86_64, x86_64)':
        item['conclusion'] = 'failure'
        item['steps'][0]['conclusion'] = 'failure'
rc, out = run(x86_failure, 'RELEASE NOT REQUESTED')
check(rc != 0 and f'architecture builds: {len(archs)-1} succeeded of {len(archs)} run' in out,
      'a real x86_64 QEMU failure still fails the architecture build gate')
check('| RELEASE NOT REQUESTED | release |' in out, 'the skipped release job is labelled RELEASE NOT REQUESTED')

blocked = jobs(); [j.update(conclusion='failure') for j in blocked if j['name'] == 'release-gate']
rc, out = run(blocked, 'BLOCKED')
check(rc == 0, 'explicitly requested release BLOCKED by the gate: no second error from the audit')
check('| BLOCKED | release-gate |' in out and 'PASSED with BLOCKED release' in out, 'the block is reported once, as BLOCKED')
check('::error::' not in out, 'no duplicate ::error:: annotation')

rc, out = run(blocked, '')
check(rc != 0 and "mandatory job 'release-gate' concluded 'failure'" in out, 'a gate failure with no BLOCKED status still FAILS')

bt = [dict(j, conclusion='failure') if j['name'] in ('test', 'release-gate') else j for j in jobs()]
rc, out = run(bt, 'BLOCKED')
check(rc != 0 and "mandatory job 'test' concluded 'failure'" in out, 'BLOCKED never hides a failed test')

ls = [dict(j, conclusion='skipped') if j['name'] == 'live-smoke' else j for j in jobs()]
rc, out = run(ls, 'RELEASE NOT REQUESTED')
check(rc != 0, 'a skipped mandatory live-smoke job FAILS')

short = [j for j in jobs() if j['name'] != f'build ({archs[0]}, {archs[0]})']
rc, out = run(short, 'RELEASE NOT REQUESTED')
check(rc != 0 and 'architecture builds' in out, 'a missing architecture build FAILS')

rc, out = run(jobs(), 'PUBLISH ALLOWED')
check(rc != 0, 'a skipped release job after PUBLISH ALLOWED is an unexplained skip and FAILS')

# Section 21: the QEMU evidence is delivered as one artifact per OpenWrt
# version, named `openwrt-test-<version>`, and it carries a summary.txt whose
# last line is `RESULT: PASS` or `RESULT: FAIL` - for a passing run and for a
# run that failed before it could claim anything.
with open(os.path.join(ROOT, '.github/workflows/openwrt-qemu-smoke.yml')) as _q_fh:
    qemu_wf = _q_fh.read()
check('name: openwrt-test-${{ matrix.release }}' in qemu_wf,
      'the QEMU evidence artifact is named openwrt-test-<version>')
check('.../summary.txt' in qemu_wf or 'summary.txt' in qemu_wf,
      'the QEMU evidence artifact uploads summary.txt')
with open(os.path.join(ROOT, 'test/openwrt-qemu-smoke.py')) as _sm_fh:
    smoke_src = _sm_fh.read()
check('RESULT: PASS\\n' in smoke_src, 'the smoke script writes RESULT: PASS into summary.txt')
check('RESULT: FAIL\\n' in smoke_src, 'the smoke script writes RESULT: FAIL for a failed run')

print(f'ci-audit: {passed} passed, {failed} failed')
sys.exit(1 if failed else 0)
