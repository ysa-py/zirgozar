#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Regression test for .github/scripts/ci_control.sh: a test-only run reports NOT
# APPLICABLE / NO RELEASE REQUESTED, and publication is BLOCKED unless every
# gate holds. Uses a stub `gh`; needs bash and the repository files only.
set -u
cd "$(dirname "$0")/.." || exit 1
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
pass=0; fail=0
ok()  { pass=$((pass + 1)); echo "  ok   - $1"; }
bad() { fail=$((fail + 1)); echo "  FAIL - $1"; }
printf '#!/bin/sh\necho "gh: HTTP 404: Not Found" >&2\nexit 1\n' > "$W/gh404"; chmod +x "$W/gh404"
printf '#!/bin/sh\nexit 0\n' > "$W/ghexists"; chmod +x "$W/ghexists"
tag="v$(sed -n 's/^VERSION=//p' build/packages.inc.sh)-r$(sed -n 's/^RELEASE=//p' build/packages.inc.sh)"
ctl() { sub="$1"; shift; : > "$W/sum"; : > "$W/out"; env GH_BIN="$W/gh404" REPO=x/y GITHUB_STEP_SUMMARY="$W/sum" GITHUB_OUTPUT="$W/out" "$@" bash .github/scripts/ci_control.sh "$sub" > "$W/log" 2>&1; echo $? > "$W/rc"; }
rc() { cat "$W/rc"; }
has() { grep -qF -- "$1" "$W/log" "$W/sum" "$W/out"; }

ctl plan EVENT=workflow_dispatch REF=refs/heads/master REF_NAME=master INPUT_PUBLISH_RELEASE=false
{ has 'release_requested=false' && has 'NO RELEASE REQUESTED — Build and testing only.'; } && ok 'manual run without publish_release requests no release' || bad 'manual test-only plan'
ctl plan EVENT=workflow_dispatch REF=refs/heads/master REF_NAME=master INPUT_PUBLISH_RELEASE=true
has 'release_requested=true' && ok 'publish_release=true requests a release' || bad 'publish_release plan'
ctl plan EVENT=push REF=refs/heads/master REF_NAME=master HEAD_COMMIT_MESSAGE='fix typo'
has 'release_requested=false' && ok 'an ordinary master push requests no release' || bad 'master push plan'
ctl plan EVENT=push REF=refs/heads/master REF_NAME=master HEAD_COMMIT_MESSAGE='Release 1.2.3'
has 'release_requested=true' && ok "a 'Release ' commit on master requests a release" || bad 'release commit plan'
ctl plan EVENT=workflow_dispatch REF=refs/heads/master REF_NAME=master INPUT_PUBLISH_RELEASE=true HAVE_RELEASE_KEY=false
{ has 'release_requested=true' && has 'release_signing=false' && has 'ZGZ_RELEASE_APK_KEY secret is not configured'; } && ok 'plan: release without the signing secret builds with an ephemeral key and says so' || bad 'plan missing key'
ctl plan EVENT=workflow_dispatch REF=refs/heads/master REF_NAME=master INPUT_PUBLISH_RELEASE=true HAVE_RELEASE_KEY=true
has 'release_signing=true' && ok 'plan: release with the secret configured signs with the release key' || bad 'plan with key'
ctl plan EVENT=workflow_dispatch REF=refs/heads/master REF_NAME=master INPUT_PUBLISH_RELEASE=false HAVE_RELEASE_KEY=true
has 'release_signing=false' && ok 'plan: a test-only run never uses the release key' || bad 'plan test-only signing'
ctl notes PLAN_VALIDATE_NOTES=false PLAN_TAG="$tag"
has 'NOT APPLICABLE — This is a test-only execution.' && [ "$(rc)" = 0 ] && ok 'notes: test-only run reports NOT APPLICABLE' || bad 'notes NOT APPLICABLE'
ctl notes PLAN_VALIDATE_NOTES=true PLAN_TAG="$tag"
has 'PASSED' && ok "notes: validation of the real $tag notes passes" || bad 'notes validation'
ctl notes PLAN_VALIDATE_NOTES=true PLAN_TAG=v0.0.1-r1
[ "$(rc)" != 0 ] && has 'FAILED' && ok 'notes: missing Persian/English notes fail validation' || bad 'notes must fail when missing'
ctl cancel EVENT=workflow_dispatch REF=refs/heads/master
has 'NOT APPLICABLE' && [ "$(rc)" = 0 ] && ok 'cancel: manual run reports NOT APPLICABLE' || bad 'cancel NA'
ctl decide PLAN_RELEASE_REQUESTED=false
has 'RELEASE NOT REQUESTED' && has 'publish=false' && [ "$(rc)" = 0 ] && ok 'decide: nothing requested => RELEASE NOT REQUESTED' || bad 'decide not requested'
G="EVENT=workflow_dispatch REF=refs/heads/master HAVE_RELEASE_KEY=true PLAN_RELEASE_REQUESTED=true PLAN_TAG=$tag RES_TEST=success RES_SECURITY=success RES_LIVE_SMOKE=success RES_BUILD=success"
# shellcheck disable=SC2086
ctl decide $G
has 'publish=true' && [ "$(rc)" = 0 ] && ok 'decide: all gates green => PUBLISH ALLOWED' || bad 'decide allowed'
# shellcheck disable=SC2086
ctl decide $G HAVE_RELEASE_KEY=false
has 'publish=false' && has 'ZGZ_RELEASE_APK_KEY repository secret is not configured' && [ "$(rc)" != 0 ] && ok 'decide: a missing signing secret blocks publication with one clear reason' || bad 'decide missing key'
# shellcheck disable=SC2086
ctl decide $G RES_LIVE_SMOKE=skipped
has 'publish=false' && has BLOCKED && [ "$(rc)" != 0 ] && ok 'decide: a skipped live-smoke blocks publication' || bad 'decide live-smoke'
# shellcheck disable=SC2086
ctl decide $G RES_BUILD=failure
has 'publish=false' && [ "$(rc)" != 0 ] && ok 'decide: a failed architecture build blocks publication' || bad 'decide build'
# shellcheck disable=SC2086
ctl decide $G RES_SECURITY=failure
has 'publish=false' && [ "$(rc)" != 0 ] && ok 'decide: a failed security workflow blocks publication' || bad 'decide security'
# shellcheck disable=SC2086
ctl decide $G REF=refs/heads/feature
has 'publish=false' && [ "$(rc)" != 0 ] && ok 'decide: manual publication from a feature branch is blocked' || bad 'decide branch'
# shellcheck disable=SC2086
ctl decide $G PLAN_TAG=v0.0.1-r1
has 'publish=false' && [ "$(rc)" != 0 ] && ok 'decide: a tag that does not match the tree version is blocked' || bad 'decide tag'
# shellcheck disable=SC2086
ctl decide $G GH_BIN="$W/ghexists"
has 'already exists' && has 'publish=false' && ok 'decide: an existing release (duplicate tag) is blocked' || bad 'decide duplicate'
# shellcheck disable=SC2086
ctl decide $G GH_BIN="$W/ghexists" INPUT_OVERWRITE_EXISTING=true
has 'publish=true' && ok 'decide: overwrite_existing=true permits replacing it' || bad 'decide overwrite'
# the missing-key reason is actionable
ctl decide $G HAVE_RELEASE_KEY=false
has 'tools/make-release-key.sh' && ok 'decide: the missing-key reason names the one-time fix' || bad 'decide key hint'

# static guards: noise that used to be repeated by every architecture job
if grep -nE '::(notice|warning)::.*signing key' .github/workflows/release.yml >/dev/null; then
	bad 'release.yml annotates the missing signing key from the build matrix (30x duplicate annotation)'
else
	ok 'the missing signing key is not annotated once per architecture job'
fi
if git ls-files | grep -E '(^|/)__pycache__/|\.pyc$' >/dev/null; then
	bad 'compiled Python is committed (Scorecard: binary artifacts)'
else
	ok 'no compiled Python is committed'
fi

echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
