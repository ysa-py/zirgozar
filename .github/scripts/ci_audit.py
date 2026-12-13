#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-or-later
"""Skipped-step audit for the "Build and release packages" workflow.

Reads the jobs and steps of the *current* run through the GitHub API, labels
every job PASSED / FAILED / NOT RUN / NOT APPLICABLE / BLOCKED / RELEASE NOT
REQUESTED, lists every skipped job and step with a classification, and exits
non-zero when a mandatory job did not succeed or when something was skipped
for a reason that is not on the explicit allow-list.  A skip that nobody
explained is a defect, not a result.
"""
import json, os, re, subprocess, sys

repo, run_id = os.environ['REPO'], os.environ['RUN_ID']
gate_status = os.environ.get('GATE_STATUS', '')          # PUBLISH ALLOWED / BLOCKED / RELEASE NOT REQUESTED
summary = os.environ.get('GITHUB_STEP_SUMMARY')
me = os.environ.get('SELF_JOB', 'ci-summary')

def gh_jobs():
    out = subprocess.run(['gh', 'api', '--paginate', f'repos/{repo}/actions/runs/{run_id}/jobs?per_page=100',
                          '--jq', '.jobs[] | @json'], capture_output=True, text=True, check=True).stdout
    return [json.loads(l) for l in out.splitlines() if l.strip()]

wf = open('.github/workflows/release.yml').read()
expected_builds = len(set(re.findall(r'^\s+openwrt_arch:\s*(\S+)', wf, re.M)))

# Steps that are legitimately skipped, with the reason that is shown to the user.
ALLOWED_STEP_SKIPS = [
    (r'^Build the OpenWrt GitHub Tunnel crypto helper \(AC1304 ARMv7 only\)$', 'architecture-specific helper is built only for the AC1304 ARMv7 target'),
    (r'^Keep diagnostics', 'failure-only diagnostics upload; skipped when nothing failed'),
]
MANDATORY = ['test', 'live-smoke', 'release-gate']

rows, skips, problems, blocked_notes = [], [], [], []
jobs = [j for j in gh_jobs() if j['name'] != me]
builds = [j for j in jobs if j['name'].startswith('build (')]
by_name = {j['name']: j for j in jobs}

# An explicitly requested release that the gate refused is BLOCKED, not an
# unexplained failure: the gate job already printed the reasons as errors, so
# the audit reports it once as BLOCKED instead of raising the same error again.
gate_blocked = gate_status == 'BLOCKED'

def label(j):
    c = j['conclusion']
    if j['name'] == 'release-gate' and c == 'failure' and gate_blocked: return 'BLOCKED'
    if c == 'success': return 'PASSED'
    if c in ('failure', 'cancelled', 'timed_out', 'action_required'): return 'FAILED'
    if c == 'skipped':
        if j['name'] == 'release':
            return {'RELEASE NOT REQUESTED': 'RELEASE NOT REQUESTED', 'BLOCKED': 'BLOCKED'}.get(gate_status, 'NOT RUN')
        return 'NOT RUN'
    return 'NOT RUN'

for j in sorted(jobs, key=lambda x: x['name']):
    lab = label(j)
    rows.append((lab, j['name'], j['conclusion'] or j['status']))
    if j['conclusion'] == 'skipped':
        if j['name'] == 'release' and gate_status in ('RELEASE NOT REQUESTED', 'BLOCKED'):
            skips.append((j['name'], '(whole job)', f'legitimate: release gate reported {gate_status}'))
        elif any(x['conclusion'] in ('failure', 'cancelled', 'timed_out') for x in jobs):
            skips.append((j['name'], '(whole job)', 'consequence: a prerequisite job failed (see FAILED jobs)'))
        else:
            skips.append((j['name'], '(whole job)', 'UNEXPECTED'))
            problems.append(f"job '{j['name']}' was skipped without an explanation")
    failed_step = next((s['name'] for s in j.get('steps', []) if s['conclusion'] == 'failure'), None)
    for s in j.get('steps', []):
        if s['conclusion'] == 'skipped':
            reason = next((r for p, r in ALLOWED_STEP_SKIPS if re.search(p, s['name'])), None)
            if reason is None and j['conclusion'] in ('failure', 'cancelled', 'timed_out') and failed_step:
                reason = f"consequence of the failure of step '{failed_step}' in this job (the failure itself is reported as FAILED)"
            skips.append((j['name'], s['name'], reason if reason and reason.startswith('consequence') else (('legitimate: ' + reason) if reason else 'UNEXPECTED')))
            if not reason:
                problems.append(f"step '{s['name']}' in job '{j['name']}' was skipped without an explanation")

for name in MANDATORY:
    j = by_name.get(name)
    if j is None: problems.append(f"mandatory job '{name}' did not run at all")
    elif name == 'release-gate' and j['conclusion'] == 'failure' and gate_blocked:
        blocked_notes.append('publication was explicitly requested and the release gate BLOCKED it (reasons are in the release-gate job); nothing was published')
    elif j['conclusion'] != 'success': problems.append(f"mandatory job '{name}' concluded '{j['conclusion']}'")
sec = [j for j in jobs if j['name'].startswith('security /')]
if not sec: problems.append("the reusable security workflow produced no jobs")
for j in sec:
    if j['conclusion'] != 'success': problems.append(f"security job '{j['name']}' concluded '{j['conclusion']}'")
if len([j for j in jobs if j['name'] == 'live-smoke']) != 1:
    problems.append('the Xray live smoke test must run exactly once (found %d live-smoke jobs)' % len([j for j in jobs if j['name'] == 'live-smoke']))
ok_builds = [j for j in builds if j['conclusion'] == 'success']
if len(builds) != expected_builds or len(ok_builds) != expected_builds:
    problems.append(f'architecture builds: {len(ok_builds)} succeeded of {len(builds)} run; the matrix defines {expected_builds}')
for j in jobs:
    if j['conclusion'] == 'failure' and j['name'] not in MANDATORY and not j['name'].startswith('build ('):
        problems.append(f"job '{j['name']}' failed")

lines = ['', '## CI/CD audit', '', f'Release gate: **{gate_status or "n/a"}**', '',
         f'Architecture builds: **{len(ok_builds)}/{expected_builds} succeeded**', '',
         '| Status | Job | Conclusion |', '|---|---|---|']
lines += [f'| {a} | {b} | {c} |' for a, b, c in rows if not b.startswith('build (')]
lines += ['', '### Skipped-step audit', '']
if skips:
    lines += ['| Job | Step | Classification |', '|---|---|---|'] + [f'| {a} | {b} | {c} |' for a, b, c in skips]
else:
    lines.append('No job or step was skipped.')
lines += ['', '### Verdict', '']
if problems:
    lines += [f'**FAILED** — {len(problems)} problem(s):'] + [f'- {p}' for p in problems]
elif blocked_notes:
    lines += ['**PASSED with BLOCKED release** — every test and build succeeded and every skip is explained.'] + [f'- BLOCKED: {n}' for n in blocked_notes]
else:
    lines.append('**PASSED** — every mandatory job succeeded and every skip is explained.')
text = '\n'.join(lines) + '\n'
print(text)
if summary:
    open(summary, 'a').write(text)
for p in problems: print(f'::error::{p}')
sys.exit(1 if problems else 0)
, 'legitimate architecture-specific skip: this helper is packaged only for the AC1304 ARMv7 target'),
    (r'^Post ', 'post-action cleanup that the action itself did not need'),
    (r'^Keep diagnostics', 'failure-only diagnostics upload; skipped when nothing failed'),
]
MANDATORY = ['test', 'live-smoke', 'release-gate']

rows, skips, problems, blocked_notes = [], [], [], []
jobs = [j for j in gh_jobs() if j['name'] != me]
builds = [j for j in jobs if j['name'].startswith('build (')]
by_name = {j['name']: j for j in jobs}

# An explicitly requested release that the gate refused is BLOCKED, not an
# unexplained failure: the gate job already printed the reasons as errors, so
# the audit reports it once as BLOCKED instead of raising the same error again.
gate_blocked = gate_status == 'BLOCKED'

def label(j):
    c = j['conclusion']
    if j['name'] == 'release-gate' and c == 'failure' and gate_blocked: return 'BLOCKED'
    if c == 'success': return 'PASSED'
    if c in ('failure', 'cancelled', 'timed_out', 'action_required'): return 'FAILED'
    if c == 'skipped':
        if j['name'] == 'release':
            return {'RELEASE NOT REQUESTED': 'RELEASE NOT REQUESTED', 'BLOCKED': 'BLOCKED'}.get(gate_status, 'NOT RUN')
        return 'NOT RUN'
    return 'NOT RUN'

for j in sorted(jobs, key=lambda x: x['name']):
    lab = label(j)
    rows.append((lab, j['name'], j['conclusion'] or j['status']))
    if j['conclusion'] == 'skipped':
        if j['name'] == 'release' and gate_status in ('RELEASE NOT REQUESTED', 'BLOCKED'):
            skips.append((j['name'], '(whole job)', f'legitimate: release gate reported {gate_status}'))
        elif any(x['conclusion'] in ('failure', 'cancelled', 'timed_out') for x in jobs):
            skips.append((j['name'], '(whole job)', 'consequence: a prerequisite job failed (see FAILED jobs)'))
        else:
            skips.append((j['name'], '(whole job)', 'UNEXPECTED'))
            problems.append(f"job '{j['name']}' was skipped without an explanation")
    failed_step = next((s['name'] for s in j.get('steps', []) if s['conclusion'] == 'failure'), None)
    for s in j.get('steps', []):
        if s['conclusion'] == 'skipped':
            reason = next((r for p, r in ALLOWED_STEP_SKIPS if re.search(p, s['name'])), None)
            if reason is None and j['conclusion'] in ('failure', 'cancelled', 'timed_out') and failed_step:
                reason = f"consequence of the failure of step '{failed_step}' in this job (the failure itself is reported as FAILED)"
            skips.append((j['name'], s['name'], reason if reason and reason.startswith('consequence') else (('legitimate: ' + reason) if reason else 'UNEXPECTED')))
            if not reason:
                problems.append(f"step '{s['name']}' in job '{j['name']}' was skipped without an explanation")

for name in MANDATORY:
    j = by_name.get(name)
    if j is None: problems.append(f"mandatory job '{name}' did not run at all")
    elif name == 'release-gate' and j['conclusion'] == 'failure' and gate_blocked:
        blocked_notes.append('publication was explicitly requested and the release gate BLOCKED it (reasons are in the release-gate job); nothing was published')
    elif j['conclusion'] != 'success': problems.append(f"mandatory job '{name}' concluded '{j['conclusion']}'")
sec = [j for j in jobs if j['name'].startswith('security /')]
if not sec: problems.append("the reusable security workflow produced no jobs")
for j in sec:
    if j['conclusion'] != 'success': problems.append(f"security job '{j['name']}' concluded '{j['conclusion']}'")
if len([j for j in jobs if j['name'] == 'live-smoke']) != 1:
    problems.append('the Xray live smoke test must run exactly once (found %d live-smoke jobs)' % len([j for j in jobs if j['name'] == 'live-smoke']))
ok_builds = [j for j in builds if j['conclusion'] == 'success']
if len(builds) != expected_builds or len(ok_builds) != expected_builds:
    problems.append(f'architecture builds: {len(ok_builds)} succeeded of {len(builds)} run; the matrix defines {expected_builds}')
for j in jobs:
    if j['conclusion'] == 'failure' and j['name'] not in MANDATORY and not j['name'].startswith('build ('):
        problems.append(f"job '{j['name']}' failed")

lines = ['', '## CI/CD audit', '', f'Release gate: **{gate_status or "n/a"}**', '',
         f'Architecture builds: **{len(ok_builds)}/{expected_builds} succeeded**', '',
         '| Status | Job | Conclusion |', '|---|---|---|']
lines += [f'| {a} | {b} | {c} |' for a, b, c in rows if not b.startswith('build (')]
lines += ['', '### Skipped-step audit', '']
if skips:
    lines += ['| Job | Step | Classification |', '|---|---|---|'] + [f'| {a} | {b} | {c} |' for a, b, c in skips]
else:
    lines.append('No job or step was skipped.')
lines += ['', '### Verdict', '']
if problems:
    lines += [f'**FAILED** — {len(problems)} problem(s):'] + [f'- {p}' for p in problems]
elif blocked_notes:
    lines += ['**PASSED with BLOCKED release** — every test and build succeeded and every skip is explained.'] + [f'- BLOCKED: {n}' for n in blocked_notes]
else:
    lines.append('**PASSED** — every mandatory job succeeded and every skip is explained.')
text = '\n'.join(lines) + '\n'
print(text)
if summary:
    open(summary, 'a').write(text)
for p in problems: print(f'::error::{p}')
sys.exit(1 if problems else 0)
