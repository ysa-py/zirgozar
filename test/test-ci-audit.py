#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-or-later
"""Regression tests for the CI job, skipped-step, QEMU artifact and summary audit."""
import json, os, re, subprocess, sys, tempfile
from pathlib import Path

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), '..')
wf = open(os.path.join(ROOT, '.github/workflows/release.yml')).read()
archs = sorted(set(re.findall(r'^\s+openwrt_arch:\s*(\S+)', wf, re.M)))
assert archs, 'no architecture matrix found'

QEMU_STEP = 'Boot OpenWrt 25.12.6 APK and 24.10.8 IPK in System QEMU'
INIT_STEP = 'Initialize versioned OpenWrt QEMU evidence'
UPLOAD_25 = 'Upload OpenWrt 25.12.6 QEMU evidence'
UPLOAD_24 = 'Upload OpenWrt 24.10.8 QEMU evidence'
REQUIRED_ARTIFACTS = ('openwrt-test-25.12.6', 'openwrt-test-24.10.8')

def job(name, conclusion='success', steps=None):
    return {'name': name, 'conclusion': conclusion, 'status': 'completed', 'steps': steps or []}

def jobs(**over):
    base = {
        'test': 'success', 'live-smoke': 'success', 'apk-tool': 'success',
        'release-gate': 'success', 'release': 'skipped',
        'security / source-security': 'success',
    }
    base.update(over)
    out = [job(name, conclusion) for name, conclusion in base.items()]
    for arch in archs:
        x86 = arch == 'x86_64'
        steps = [
            {'name': INIT_STEP, 'conclusion': 'success' if x86 else 'skipped'},
            {'name': QEMU_STEP, 'conclusion': 'success' if x86 else 'skipped'},
            {'name': UPLOAD_25, 'conclusion': 'success' if x86 else 'skipped'},
            {'name': UPLOAD_24, 'conclusion': 'success' if x86 else 'skipped'},
        ]
        out.append(job(f'build ({arch}, {arch})', steps=steps))
    out.append(job('ci-summary', 'in_progress'))
    return out

PASS_SUMMARIES = {
    'openwrt-test-25.12.6': (
        'PASS: booted official OpenWrt 25.12.6 x86_64 system image\n'
        'PASS: baseline APK install completed with --allow-untrusted\n'
        'PASS: signed APK installed without --allow-untrusted\n'
        'RESULT: PASS\n'),
    'openwrt-test-24.10.8': (
        'PASS: booted official OpenWrt 24.10.8 x86_64 system image\n'
        'PASS: installed real Zirgozar IPK using OpenWrt opkg\n'
        'WARN: signed APK path is not applicable to opkg/IPK\n'
        'RESULT: PASS\n'),
}

LAST_CHILD_OUTPUT = ""

def run(job_list, gate, artifact_names=None, summary_overrides=None, missing_summaries=()):
    global LAST_CHILD_OUTPUT
    directory = tempfile.mkdtemp()
    shim = os.path.join(directory, 'gh')
    jobs_file = os.path.join(directory, 'jobs.jsonl')
    artifacts_file = os.path.join(directory, 'artifacts.jsonl')
    fixture_root = Path(directory) / 'fixture-artifacts'
    fixture_root.mkdir()
    with open(jobs_file, 'w') as stream:
        stream.write('\n'.join(json.dumps(item) for item in job_list) + '\n')
    names = REQUIRED_ARTIFACTS if artifact_names is None else artifact_names
    with open(artifacts_file, 'w') as stream:
        for name in names:
            stream.write(json.dumps({'name':name,'expired':False,'size_in_bytes':1234})+'\n')
            if name not in missing_summaries:
                (fixture_root/name).mkdir(parents=True,exist_ok=True)
                content=(summary_overrides or {}).get(name,PASS_SUMMARIES.get(name,''))
                (fixture_root/name/'summary.txt').write_text(content)
    shim_content = '''#!/bin/sh
case "$*" in
  *"/actions/runs/"*"/jobs?per_page=100"*) cat "$JOBS_FILE" ;;
  *"/actions/runs/"*"/artifacts?per_page=100"*) cat "$ARTIFACTS_FILE" ;;
  "run download "*)
    name=""; dest=""
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --name) shift; name="$1" ;;
        --dir) shift; dest="$1" ;;
      esac
      shift
    done
    mkdir -p "$dest"
    if [ -f "$ARTIFACT_FIXTURE_DIR/$name/summary.txt" ]; then
      cp "$ARTIFACT_FIXTURE_DIR/$name/summary.txt" "$dest/summary.txt"
    fi
    ;;
  *) echo "unexpected gh arguments" >&2; exit 97 ;;
esac
'''
    with open(shim, 'w') as stream:
        stream.write(shim_content)
    os.chmod(shim, 0o755)
    env = dict(os.environ, PATH=directory+os.pathsep+os.environ['PATH'],
               JOBS_FILE=jobs_file, ARTIFACTS_FILE=artifacts_file,
               ARTIFACT_FIXTURE_DIR=str(fixture_root),
               REPO='x/y', RUN_ID='1', GATE_STATUS=gate,
               SELF_JOB='ci-summary', GITHUB_STEP_SUMMARY=os.devnull)
    proc = subprocess.run([sys.executable,'.github/scripts/ci_audit.py'],
                          cwd=ROOT,env=env,capture_output=True,text=True)
    LAST_CHILD_OUTPUT = proc.stdout + proc.stderr
    return proc.returncode, LAST_CHILD_OUTPUT

passed=failed=0
def check(condition,label):
    global passed,failed
    if condition:
        passed+=1
        print('  ok   - '+label)
    else:
        failed+=1
        print('  FAIL - '+label)
        if LAST_CHILD_OUTPUT:
            print('  CHILD OUTPUT BEGIN')
            print(LAST_CHILD_OUTPUT[-5000:])
            print('  CHILD OUTPUT END')

rc,out=run(jobs(),'RELEASE NOT REQUESTED')
check(rc==0 and '**PASSED**' in out,'all mandatory jobs and both QEMU summary artifacts: PASSED')
check('legitimate: x86_64-only System-QEMU acceptance' in out,
      'QEMU and artifact steps are explained skips for non-x86_64 matrix rows')

x86_skip=jobs()
for item in x86_skip:
    if item['name']=='build (x86_64, x86_64)': item['steps'][1]['conclusion']='skipped'
rc,out=run(x86_skip,'RELEASE NOT REQUESTED')
check(rc!=0 and QEMU_STEP in out and 'UNEXPECTED' in out,
      'skipping the x86_64 System-QEMU acceptance still FAILS')

for step_name in (INIT_STEP,UPLOAD_25,UPLOAD_24):
    missing_step=jobs()
    for item in missing_step:
        if item['name']=='build (x86_64, x86_64)':
            for step in item['steps']:
                if step['name']==step_name: step['conclusion']='skipped'
    rc,out=run(missing_step,'RELEASE NOT REQUESTED')
    check(rc!=0 and step_name in out,'skipping required evidence step '+step_name+' FAILS')

x86_failure=jobs()
for item in x86_failure:
    if item['name']=='build (x86_64, x86_64)':
        item['conclusion']='failure'
        item['steps'][1]['conclusion']='failure'
rc,out=run(x86_failure,'RELEASE NOT REQUESTED')
check(rc!=0 and f'architecture builds: {len(archs)-1} succeeded of {len(archs)} run' in out,
      'a real x86_64 QEMU failure fails the architecture build gate')
check('| RELEASE NOT REQUESTED | release |' in out,
      'skipped release is labelled RELEASE NOT REQUESTED')

missing_24=[name for name in REQUIRED_ARTIFACTS if name!='openwrt-test-24.10.8']
rc,out=run(jobs(),'RELEASE NOT REQUESTED',missing_24)
check(rc!=0 and "required OpenWrt QEMU artifact 'openwrt-test-24.10.8' is missing" in out,
      'missing OpenWrt 24.10.8 summary artifact FAILS')

no_summary={ 'openwrt-test-24.10.8': True }
rc,out=run(jobs(),'RELEASE NOT REQUESTED',missing_summaries=no_summary)
check(rc!=0 and "does not contain summary.txt at its root" in out,
      'an artifact without root summary.txt FAILS')

bad_summary={'openwrt-test-25.12.6':'PASS: booted official OpenWrt 25.12.6 x86_64 system image\nRESULT: PASS\nFAIL: late error\n'}
rc,out=run(jobs(),'RELEASE NOT REQUESTED',summary_overrides=bad_summary)
check(rc!=0 and 'lacks exactly one terminal RESULT line' in out,
      'a non-terminal or contradictory summary fails')

failed_summary={'openwrt-test-24.10.8':'FAIL: opkg install failed\nRESULT: FAIL\n'}
rc,out=run(jobs(),'RELEASE NOT REQUESTED',summary_overrides=failed_summary)
check(rc!=0 and "reports RESULT: FAIL" in out,
      'a QEMU summary with RESULT: FAIL fails the audit')

blocked=jobs(**{'release-gate':'failure'})
rc,out=run(blocked,'BLOCKED')
check(rc==0,'explicit release-gate block is not turned into a second audit error')
check('| BLOCKED | release-gate |' in out and 'PASSED with BLOCKED release' in out,
      'release gate block is shown once and labelled BLOCKED')
check('::error::' not in out,'no duplicate error annotation')

rc,out=run(blocked,'')
check(rc!=0 and "mandatory job 'release-gate' concluded 'failure'" in out,
      'gate failure without explicit BLOCKED state fails')
bad_test=jobs(**{'test':'failure','release-gate':'failure'})
rc,out=run(bad_test,'BLOCKED')
check(rc!=0 and "mandatory job 'test' concluded 'failure'" in out,
      'release BLOCKED never hides a failed test')
missing_live=jobs(**{'live-smoke':'skipped'})
rc,out=run(missing_live,'RELEASE NOT REQUESTED')
check(rc!=0,"a skipped mandatory live-smoke job FAILS")
missing_matrix=[item for item in jobs() if not item['name'].startswith('build (') or item['name']!=f'build ({archs[0]}, {archs[0]})']
rc,out=run(missing_matrix,'RELEASE NOT REQUESTED')
check(rc!=0 and 'architecture builds' in out,'a missing architecture build FAILS')
rc,out=run(jobs(),'PUBLISH ALLOWED')
check(rc!=0,'a skipped release after PUBLISH ALLOWED fails')


live_warning=jobs()
for item in live_warning:
    if item['name']=='test':
        item['steps'].append({
            'name':'Read the live list (informational, external data)',
            'outcome':'failure','conclusion':'success'
        })
rc,out=run(live_warning,'RELEASE NOT REQUESTED')
check(rc==0 and 'WARN: the optional live-list check failed' in out,
      'third-party live-list failure is reported as WARN, not silently swallowed')


live_skipped=jobs()
for item in live_skipped:
    if item['name']=='test':
        item['steps'].append({
            'name':'Read the live list (informational, external data)',
            'outcome':'skipped','conclusion':'skipped'
        })
rc,out=run(live_skipped,'RELEASE NOT REQUESTED')
check(rc==0 and 'legitimate: implicitly skipped after an earlier test failed/cancelled' in out,
      'live-list skip after an earlier failed step is an explained WARN/NOT RUN, not a second CI failure')

unexpected_continue=jobs()
for item in unexpected_continue:
    if item['name']=='test':
        item['steps'].append({
            'name':'Unexpected must-pass check',
            'outcome':'failure','conclusion':'success'
        })
rc,out=run(unexpected_continue,'RELEASE NOT REQUESTED')
check(rc!=0 and 'marked continue-on-error' in out,
      'unexpected continue-on-error failure still fails CI')

print(f'ci-audit: {passed} passed, {failed} failed')
sys.exit(1 if failed else 0)
