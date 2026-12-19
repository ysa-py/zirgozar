#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-or-later
"""Strict skipped-step, matrix, QEMU artifact and summary audit for release.yml."""
import json, os, re, subprocess, sys, tempfile
from pathlib import Path

repo, run_id = os.environ['REPO'], os.environ['RUN_ID']
gate_status = os.environ.get('GATE_STATUS', '')
summary = os.environ.get('GITHUB_STEP_SUMMARY')
me = os.environ.get('SELF_JOB', 'ci-summary')

def gh_lines(args):
    out = subprocess.run(['gh', 'api', '--paginate', *args],
                         capture_output=True, text=True, check=True).stdout
    return [line for line in out.splitlines() if line.strip()]

def gh_jobs():
    return [json.loads(line) for line in gh_lines(
        [f'repos/{repo}/actions/runs/{run_id}/jobs?per_page=100',
         '--jq', '.jobs[] | @json'])]

def gh_artifacts():
    return [json.loads(line) for line in gh_lines(
        [f'repos/{repo}/actions/runs/{run_id}/artifacts?per_page=100',
         '--jq', '.artifacts[] | @json'])]

wf = open('.github/workflows/release.yml').read()
expected_builds = len(set(re.findall(r'^\s+openwrt_arch:\s*(\S+)', wf, re.M)))
QEMU_STEP = 'Boot OpenWrt 25.12.6 APK and 24.10.8 IPK in System QEMU'
QEMU_INIT_STEP = 'Initialize versioned OpenWrt QEMU evidence'
QEMU_UPLOAD_STEPS = {
    'Upload OpenWrt 25.12.6 QEMU evidence',
    'Upload OpenWrt 24.10.8 QEMU evidence',
}
REQUIRED_ARTIFACTS = {'openwrt-test-25.12.6', 'openwrt-test-24.10.8'}
ALLOWED_STEP_SKIPS = [
    (r'^Post ', 'post-action cleanup that the action itself did not need'),
    (r'^Keep diagnostics', 'failure-only diagnostics upload; skipped when nothing failed'),
]

def conditional_skip_reason(job_name, step_name):
    if job_name == 'test' and step_name == 'Read the live list (informational, external data)':
        return 'implicitly skipped after an earlier test failed/cancelled; its reporter marks WARN/NOT RUN'
    if step_name not in {QEMU_STEP, QEMU_INIT_STEP, *QEMU_UPLOAD_STEPS}:
        return None
    if not job_name.startswith('build (') or not job_name.endswith(')'):
        return None
    arch = job_name.rsplit(',', 1)[-1][:-1].strip()
    if arch == 'x86_64':
        return None
    return 'x86_64-only System-QEMU acceptance and evidence upload; intentionally not applicable to this non-x86_64 package build'

MANDATORY = ['test', 'live-smoke', 'apk-tool', 'release-gate']
rows, skips, problems, blocked_notes, warnings = [], [], [], [], []
jobs = [job for job in gh_jobs() if job['name'] != me]
builds = [job for job in jobs if job['name'].startswith('build (')]
by_name = {job['name']: job for job in jobs}
gate_blocked = gate_status == 'BLOCKED'

def label(job):
    conclusion = job['conclusion']
    if job['name'] == 'release-gate' and conclusion == 'failure' and gate_blocked:
        return 'BLOCKED'
    if conclusion == 'success':
        return 'PASSED'
    if conclusion in ('failure', 'cancelled', 'timed_out', 'action_required'):
        return 'FAILED'
    if conclusion == 'skipped':
        if job['name'] == 'release':
            return {'RELEASE NOT REQUESTED': 'RELEASE NOT REQUESTED',
                    'BLOCKED': 'BLOCKED'}.get(gate_status, 'NOT RUN')
        return 'NOT RUN'
    return 'NOT RUN'

for job in sorted(jobs, key=lambda item: item['name']):
    rows.append((label(job), job['name'], job['conclusion'] or job['status']))
    if job['conclusion'] == 'skipped':
        if job['name'] == 'release' and gate_status in ('RELEASE NOT REQUESTED', 'BLOCKED'):
            skips.append((job['name'], '(whole job)', f'legitimate: release gate reported {gate_status}'))
        elif any(item['conclusion'] in ('failure', 'cancelled', 'timed_out') for item in jobs):
            skips.append((job['name'], '(whole job)', 'consequence: a prerequisite job failed (see FAILED jobs)'))
        else:
            skips.append((job['name'], '(whole job)', 'UNEXPECTED'))
            problems.append(f"job '{job['name']}' was skipped without an explanation")
    failed_step = next((step['name'] for step in job.get('steps', [])
                        if step['conclusion'] == 'failure'), None)
    for step in job.get('steps', []):
        if step['conclusion'] == 'skipped':
            reason = next((text for pattern, text in ALLOWED_STEP_SKIPS
                           if re.search(pattern, step['name'])), None)
            if reason is None:
                reason = conditional_skip_reason(job['name'], step['name'])
            if reason is None and job['conclusion'] in ('failure', 'cancelled', 'timed_out') and failed_step:
                reason = f"consequence of the failure of step '{failed_step}' in this job (the failure itself is reported as FAILED)"
            skips.append((job['name'], step['name'],
                          reason if reason and reason.startswith('consequence')
                          else (('legitimate: ' + reason) if reason else 'UNEXPECTED')))
            if not reason:
                problems.append(f"step '{step['name']}' in job '{job['name']}' was skipped without an explanation")

for name in MANDATORY:
    job = by_name.get(name)
    if job is None:
        problems.append(f"mandatory job '{name}' did not run at all")
    elif name == 'release-gate' and job['conclusion'] == 'failure' and gate_blocked:
        blocked_notes.append('publication was explicitly requested and the release gate BLOCKED it (reasons are in the release-gate job); nothing was published')
    elif job['conclusion'] != 'success':
        problems.append(f"mandatory job '{name}' concluded '{job['conclusion']}'")

security_jobs = [job for job in jobs if job['name'].startswith('security /')]
if not security_jobs:
    problems.append("the reusable security workflow produced no jobs")
for job in security_jobs:
    if job['conclusion'] != 'success':
        problems.append(f"security job '{job['name']}' concluded '{job['conclusion']}'")
live_jobs = [job for job in jobs if job['name'] == 'live-smoke']
if len(live_jobs) != 1:
    problems.append(f'the Xray live smoke test must run exactly once (found {len(live_jobs)})')

ok_builds = [job for job in builds if job['conclusion'] == 'success']
if len(builds) != expected_builds or len(ok_builds) != expected_builds:
    problems.append(f'architecture builds: {len(ok_builds)} succeeded of {len(builds)} run; the matrix defines {expected_builds}')

artifacts = gh_artifacts()
artifact_map = {item.get('name'): item for item in artifacts}
for name in sorted(REQUIRED_ARTIFACTS):
    artifact = artifact_map.get(name)
    if artifact is None:
        problems.append(f"required OpenWrt QEMU artifact '{name}' is missing")
    elif artifact.get('expired') is True:
        problems.append(f"required OpenWrt QEMU artifact '{name}' is already expired")
    elif int(artifact.get('size_in_bytes') or 0) <= 0:
        problems.append(f"required OpenWrt QEMU artifact '{name}' is empty")

def validate_artifact_summaries() -> dict[str, str]:
    contents = {}
    with tempfile.TemporaryDirectory(prefix='zirgozar-qemu-artifacts-') as temporary:
        root = Path(temporary)
        for name in sorted(REQUIRED_ARTIFACTS):
            if name not in artifact_map:
                continue
            destination = root / name
            command = [
                'gh', 'run', 'download', str(run_id), '--repo', repo,
                '--name', name, '--dir', str(destination),
            ]
            downloaded = subprocess.run(command, capture_output=True, text=True)
            if downloaded.returncode != 0:
                problems.append(f"could not download required QEMU artifact '{name}'")
                continue
            summary_file = destination / 'summary.txt'
            if not summary_file.is_file():
                problems.append(f"QEMU artifact '{name}' does not contain summary.txt at its root")
                continue
            try:
                raw = summary_file.read_text(encoding='utf-8')
            except (OSError, UnicodeError):
                problems.append(f"QEMU artifact '{name}' summary.txt could not be read as UTF-8")
                continue
            lines = raw.splitlines()
            terminal = [line for line in lines if line in ('RESULT: PASS', 'RESULT: FAIL')]
            if len(terminal) != 1 or not lines or lines[-1] != terminal[0]:
                problems.append(f"QEMU artifact '{name}' summary.txt lacks exactly one terminal RESULT line")
                continue
            if terminal[0] == 'RESULT: FAIL':
                problems.append(f"QEMU artifact '{name}' reports RESULT: FAIL")
            else:
                if any(line.startswith('FAIL:') for line in lines):
                    problems.append(f"QEMU artifact '{name}' contains FAIL lines but reports RESULT: PASS")
                if not any(line.startswith('PASS: booted official OpenWrt ') for line in lines):
                    problems.append(f"QEMU artifact '{name}' lacks the OpenWrt boot PASS line")
                if not any(line.startswith('PASS:') and 'install' in line.lower() for line in lines):
                    problems.append(f"QEMU artifact '{name}' lacks the package installation PASS line")
            contents[name] = raw
    return contents

validated_summaries = validate_artifact_summaries()

for job in jobs:
    if job['conclusion'] == 'failure' and job['name'] not in MANDATORY and not job['name'].startswith('build ('):
        problems.append(f"job '{job['name']}' failed")
    for step in job.get('steps', []):
        if step.get('outcome') == 'failure' and step.get('conclusion') == 'success':
            if job['name'] == 'test' and step['name'] == 'Read the live list (informational, external data)':
                warnings.append('the optional live-list check failed against external data; deterministic local/package gates remain mandatory')
            else:
                problems.append(f"step '{step['name']}' in job '{job['name']}' failed but was marked continue-on-error")

lines = ['', '## CI/CD audit', '', f'Release gate: **{gate_status or "n/a"}**', '',
         f'Architecture builds: **{len(ok_builds)}/{expected_builds} succeeded**', '',
         '| Status | Job | Conclusion |', '|---|---|---|']
lines += [f'| {a} | {b} | {c} |' for a, b, c in rows if not b.startswith('build (')]
lines += ['', '### OpenWrt QEMU artifacts', '',
          '| Artifact | Status | Bytes |', '|---|---|---:|']
for name in sorted(REQUIRED_ARTIFACTS):
    artifact = artifact_map.get(name)
    if artifact is None:
        lines.append(f'| {name} | MISSING | 0 |')
    else:
        state = 'EXPIRED' if artifact.get('expired') else 'PRESENT'
        lines.append(f'| {name} | {state} | {int(artifact.get("size_in_bytes") or 0)} |')
lines += ['', '### Skipped-step audit', '']
if skips:
    lines += ['| Job | Step | Classification |', '|---|---|---|']
    lines += [f'| {a} | {b} | {c} |' for a, b, c in skips]
else:
    lines.append('No job or step was skipped.')
lines += ['', '### Verdict', '']
if problems:
    lines += [f'**FAILED** — {len(problems)} problem(s):'] + [f'- {problem}' for problem in problems]
elif blocked_notes:
    lines += ['**PASSED with BLOCKED release** — every test and build succeeded and every skip is explained.'] + [f'- BLOCKED: {note}' for note in blocked_notes]
    lines += [f'- WARN: {warning}' for warning in warnings]
elif warnings:
    lines += ['**PASSED with WARN** — required jobs and QEMU artifacts passed; external informational checks failed without suppressing their outcome.']
    lines += [f'- WARN: {warning}' for warning in warnings]
else:
    lines.append('**PASSED** — every mandatory job succeeded, required QEMU artifacts contain valid summary.txt, and every skip is explained.')
report = '\n'.join(lines) + '\n'
print(report)
if summary:
    with open(summary, 'a') as output:
        output.write(report)
for problem in problems:
    print(f'::error::{problem}')
sys.exit(1 if problems else 0)
, 'implicitly skipped after an earlier test failed/cancelled; its reporter marks WARN/NOT RUN'),
]

def conditional_skip_reason(job_name, step_name):
    if step_name != QEMU_STEP and step_name != QEMU_INIT_STEP and step_name not in QEMU_UPLOAD_STEPS:
        return None
    match = re.fullmatch(r'build \([^,]+,\s*([^)]+)\)', job_name)
    if not match:
        return None
    arch = match.group(1).strip()
    if arch == 'x86_64':
        return None
    return 'x86_64-only System-QEMU acceptance and evidence upload; intentionally not applicable to this non-x86_64 package build'

MANDATORY = ['test', 'live-smoke', 'apk-tool', 'release-gate']
rows, skips, problems, blocked_notes, warnings = [], [], [], [], []
jobs = [job for job in gh_jobs() if job['name'] != me]
builds = [job for job in jobs if job['name'].startswith('build (')]
by_name = {job['name']: job for job in jobs}
gate_blocked = gate_status == 'BLOCKED'

def label(job):
    conclusion = job['conclusion']
    if job['name'] == 'release-gate' and conclusion == 'failure' and gate_blocked:
        return 'BLOCKED'
    if conclusion == 'success':
        return 'PASSED'
    if conclusion in ('failure', 'cancelled', 'timed_out', 'action_required'):
        return 'FAILED'
    if conclusion == 'skipped':
        if job['name'] == 'release':
            return {'RELEASE NOT REQUESTED': 'RELEASE NOT REQUESTED',
                    'BLOCKED': 'BLOCKED'}.get(gate_status, 'NOT RUN')
        return 'NOT RUN'
    return 'NOT RUN'

for job in sorted(jobs, key=lambda item: item['name']):
    rows.append((label(job), job['name'], job['conclusion'] or job['status']))
    if job['conclusion'] == 'skipped':
        if job['name'] == 'release' and gate_status in ('RELEASE NOT REQUESTED', 'BLOCKED'):
            skips.append((job['name'], '(whole job)', f'legitimate: release gate reported {gate_status}'))
        elif any(item['conclusion'] in ('failure', 'cancelled', 'timed_out') for item in jobs):
            skips.append((job['name'], '(whole job)', 'consequence: a prerequisite job failed (see FAILED jobs)'))
        else:
            skips.append((job['name'], '(whole job)', 'UNEXPECTED'))
            problems.append(f"job '{job['name']}' was skipped without an explanation")
    failed_step = next((step['name'] for step in job.get('steps', [])
                        if step['conclusion'] == 'failure'), None)
    for step in job.get('steps', []):
        if step['conclusion'] == 'skipped':
            reason = next((text for pattern, text in ALLOWED_STEP_SKIPS
                           if re.search(pattern, step['name'])), None)
            if reason is None:
                reason = conditional_skip_reason(job['name'], step['name'])
            if reason is None and job['conclusion'] in ('failure', 'cancelled', 'timed_out') and failed_step:
                reason = f"consequence of the failure of step '{failed_step}' in this job (the failure itself is reported as FAILED)"
            skips.append((job['name'], step['name'],
                          reason if reason and reason.startswith('consequence')
                          else (('legitimate: ' + reason) if reason else 'UNEXPECTED')))
            if not reason:
                problems.append(f"step '{step['name']}' in job '{job['name']}' was skipped without an explanation")

for name in MANDATORY:
    job = by_name.get(name)
    if job is None:
        problems.append(f"mandatory job '{name}' did not run at all")
    elif name == 'release-gate' and job['conclusion'] == 'failure' and gate_blocked:
        blocked_notes.append('publication was explicitly requested and the release gate BLOCKED it (reasons are in the release-gate job); nothing was published')
    elif job['conclusion'] != 'success':
        problems.append(f"mandatory job '{name}' concluded '{job['conclusion']}'")

security_jobs = [job for job in jobs if job['name'].startswith('security /')]
if not security_jobs:
    problems.append("the reusable security workflow produced no jobs")
for job in security_jobs:
    if job['conclusion'] != 'success':
        problems.append(f"security job '{job['name']}' concluded '{job['conclusion']}'")
live_jobs = [job for job in jobs if job['name'] == 'live-smoke']
if len(live_jobs) != 1:
    problems.append(f'the Xray live smoke test must run exactly once (found {len(live_jobs)})')

ok_builds = [job for job in builds if job['conclusion'] == 'success']
if len(builds) != expected_builds or len(ok_builds) != expected_builds:
    problems.append(f'architecture builds: {len(ok_builds)} succeeded of {len(builds)} run; the matrix defines {expected_builds}')

artifacts = gh_artifacts()
artifact_map = {item.get('name'): item for item in artifacts}
for name in sorted(REQUIRED_ARTIFACTS):
    artifact = artifact_map.get(name)
    if artifact is None:
        problems.append(f"required OpenWrt QEMU artifact '{name}' is missing")
    elif artifact.get('expired') is True:
        problems.append(f"required OpenWrt QEMU artifact '{name}' is already expired")
    elif int(artifact.get('size_in_bytes') or 0) <= 0:
        problems.append(f"required OpenWrt QEMU artifact '{name}' is empty")

def validate_artifact_summaries() -> dict[str, str]:
    contents = {}
    with tempfile.TemporaryDirectory(prefix='zirgozar-qemu-artifacts-') as temporary:
        root = Path(temporary)
        for name in sorted(REQUIRED_ARTIFACTS):
            if name not in artifact_map:
                continue
            destination = root / name
            command = [
                'gh', 'run', 'download', str(run_id), '--repo', repo,
                '--name', name, '--dir', str(destination),
            ]
            downloaded = subprocess.run(command, capture_output=True, text=True)
            if downloaded.returncode != 0:
                problems.append(f"could not download required QEMU artifact '{name}'")
                continue
            summary_file = destination / 'summary.txt'
            if not summary_file.is_file():
                problems.append(f"QEMU artifact '{name}' does not contain summary.txt at its root")
                continue
            try:
                raw = summary_file.read_text(encoding='utf-8')
            except (OSError, UnicodeError):
                problems.append(f"QEMU artifact '{name}' summary.txt could not be read as UTF-8")
                continue
            lines = raw.splitlines()
            terminal = [line for line in lines if line in ('RESULT: PASS', 'RESULT: FAIL')]
            if len(terminal) != 1 or not lines or lines[-1] != terminal[0]:
                problems.append(f"QEMU artifact '{name}' summary.txt lacks exactly one terminal RESULT line")
                continue
            if terminal[0] == 'RESULT: FAIL':
                problems.append(f"QEMU artifact '{name}' reports RESULT: FAIL")
            else:
                if any(line.startswith('FAIL:') for line in lines):
                    problems.append(f"QEMU artifact '{name}' contains FAIL lines but reports RESULT: PASS")
                if not any(line.startswith('PASS: booted official OpenWrt ') for line in lines):
                    problems.append(f"QEMU artifact '{name}' lacks the OpenWrt boot PASS line")
                if not any(line.startswith('PASS:') and 'install' in line.lower() for line in lines):
                    problems.append(f"QEMU artifact '{name}' lacks the package installation PASS line")
            contents[name] = raw
    return contents

validated_summaries = validate_artifact_summaries()

for job in jobs:
    if job['conclusion'] == 'failure' and job['name'] not in MANDATORY and not job['name'].startswith('build ('):
        problems.append(f"job '{job['name']}' failed")
    for step in job.get('steps', []):
        if step.get('outcome') == 'failure' and step.get('conclusion') == 'success':
            if job['name'] == 'test' and step['name'] == 'Read the live list (informational, external data)':
                warnings.append('the optional live-list check failed against external data; deterministic local/package gates remain mandatory')
            else:
                problems.append(f"step '{step['name']}' in job '{job['name']}' failed but was marked continue-on-error")

lines = ['', '## CI/CD audit', '', f'Release gate: **{gate_status or "n/a"}**', '',
         f'Architecture builds: **{len(ok_builds)}/{expected_builds} succeeded**', '',
         '| Status | Job | Conclusion |', '|---|---|---|']
lines += [f'| {a} | {b} | {c} |' for a, b, c in rows if not b.startswith('build (')]
lines += ['', '### OpenWrt QEMU artifacts', '',
          '| Artifact | Status | Bytes |', '|---|---|---:|']
for name in sorted(REQUIRED_ARTIFACTS):
    artifact = artifact_map.get(name)
    if artifact is None:
        lines.append(f'| {name} | MISSING | 0 |')
    else:
        state = 'EXPIRED' if artifact.get('expired') else 'PRESENT'
        lines.append(f'| {name} | {state} | {int(artifact.get("size_in_bytes") or 0)} |')
lines += ['', '### Skipped-step audit', '']
if skips:
    lines += ['| Job | Step | Classification |', '|---|---|---|']
    lines += [f'| {a} | {b} | {c} |' for a, b, c in skips]
else:
    lines.append('No job or step was skipped.')
lines += ['', '### Verdict', '']
if problems:
    lines += [f'**FAILED** — {len(problems)} problem(s):'] + [f'- {problem}' for problem in problems]
elif blocked_notes:
    lines += ['**PASSED with BLOCKED release** — every test and build succeeded and every skip is explained.'] + [f'- BLOCKED: {note}' for note in blocked_notes]
    lines += [f'- WARN: {warning}' for warning in warnings]
elif warnings:
    lines += ['**PASSED with WARN** — required jobs and QEMU artifacts passed; external informational checks failed without suppressing their outcome.']
    lines += [f'- WARN: {warning}' for warning in warnings]
else:
    lines.append('**PASSED** — every mandatory job succeeded, required QEMU artifacts contain valid summary.txt, and every skip is explained.')
report = '\n'.join(lines) + '\n'
print(report)
if summary:
    with open(summary, 'a') as output:
        output.write(report)
for problem in problems:
    print(f'::error::{problem}')
sys.exit(1 if problems else 0)
