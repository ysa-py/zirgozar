#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-or-later
"""Regression test for .github/scripts/ci_audit.py using a stub `gh`.

Proves that: a clean test-only run PASSES; an explicitly requested release that
the gate BLOCKED is reported once as BLOCKED and does not raise a second error;
a genuinely failed mandatory job still FAILS; and an unexplained skip FAILS.
"""
import json, os, re, subprocess, sys, tempfile

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), '..')
wf = open(os.path.join(ROOT, '.github/workflows/release.yml')).read()
archs = sorted(set(re.findall(r'^\s+openwrt_arch:\s*(\S+)', wf, re.M)))
assert archs, 'no architecture matrix found'

def job(name, conclusion='success', steps=None):
    return {'name': name, 'conclusion': conclusion, 'status': 'completed', 'steps': steps or []}

def jobs(**over):
    base = {'test': 'success', 'live-smoke': 'success', 'release-gate': 'success',
            'release': 'skipped', 'security / source-security': 'success'}
    base.update({k.replace('_', '-') if k in ('release_gate', 'live_smoke') else k: v for k, v in over.items()})
    out = [job(n, c) for n, c in base.items()]
    out += [job(f'build ({a}, {a})') for a in archs]
    out.append(job('ci-summary', 'in_progress'))
    return out

def run(job_list, gate):
    d = tempfile.mkdtemp()
    gh = os.path.join(d, 'gh')
    data = os.path.join(d, 'jobs.jsonl')
    open(data, 'w').write('\n'.join(json.dumps(j) for j in job_list) + '\n')
    open(gh, 'w').write(f'#!/bin/sh\ncat "{data}"\n')
    os.chmod(gh, 0o755)
    env = dict(os.environ, PATH=d + os.pathsep + os.environ['PATH'], REPO='x/y', RUN_ID='1',
               GATE_STATUS=gate, SELF_JOB='ci-summary', GITHUB_STEP_SUMMARY=os.devnull)
    p = subprocess.run([sys.executable, '.github/scripts/ci_audit.py'], cwd=ROOT, env=env, capture_output=True, text=True)
    return p.returncode, p.stdout + p.stderr

passed = failed = 0
def check(cond, label):
    global passed, failed
    if cond: passed += 1; print('  ok   - ' + label)
    else: failed += 1; print('  FAIL - ' + label)

rc, out = run(jobs(), 'RELEASE NOT REQUESTED')
check(rc == 0 and '**PASSED**' in out, 'test-only run: PASSED')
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

print(f'ci-audit: {passed} passed, {failed} failed')
sys.exit(1 if failed else 0)
