#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
#
# Control plane of the "Build and release packages" workflow. Every decision
# that could otherwise show up as an unexplained "skipped" step is made here,
# in plain shell, and printed with an explicit status:
#
#   PASSED | FAILED | NOT RUN | NOT APPLICABLE | BLOCKED | RELEASE NOT REQUESTED
#
# Sub-commands:  plan | cancel | notes | decide
#
# Inputs come from the environment (set by the workflow):
#   EVENT REF REF_NAME SHA RUN_ID REPO HEAD_COMMIT_MESSAGE
#   INPUT_PUBLISH_RELEASE INPUT_VALIDATE_RELEASE_NOTES INPUT_OVERWRITE_EXISTING
#   HAVE_RELEASE_KEY  ("true" when the ZGZ_RELEASE_APK_KEY secret is configured;
#                      the secret itself is never read here)
#   PLAN_RELEASE_REQUESTED PLAN_TAG PLAN_VALIDATE_NOTES      (from `plan`)
#   RES_TEST RES_SECURITY RES_LIVE_SMOKE RES_BUILD                         (for `decide`)
set -uo pipefail

SUMMARY="${GITHUB_STEP_SUMMARY:-/dev/null}"
OUT="${GITHUB_OUTPUT:-/dev/null}"
GH="${GH_BIN:-gh}"

row()  { printf '| %s | %s | %s |\n' "$1" "$2" "$3" >> "$SUMMARY"; printf '%-24s %s — %s\n' "$1" "$2" "$3"; }
head_table() { { printf '\n### %s\n\n| Status | Item | Detail |\n|---|---|---|\n' "$1"; } >> "$SUMMARY"; }
output() { printf '%s=%s\n' "$1" "$2" >> "$OUT"; }
truthy() { case "${1:-}" in true|1|yes) return 0 ;; *) return 1 ;; esac; }

version_tag() {
	local v r
	v="$(sed -n 's/^VERSION=//p' build/packages.inc.sh | head -n1)"
	r="$(sed -n 's/^RELEASE=//p' build/packages.inc.sh | head -n1)"
	[ -n "$v" ] && [ -n "$r" ] || return 1
	printf 'v%s-r%s\n' "$v" "$r"
}

# ---------------------------------------------------------------- plan
# One definition of "is a release being asked for", shared by every job.
cmd_plan() {
	local requested=false why='' tag='' validate=false expected
	expected="$(version_tag)" || { echo "::error::cannot read VERSION/RELEASE from build/packages.inc.sh"; exit 1; }
	case "$EVENT:$REF" in
		push:refs/tags/v*)  requested=true; tag="$REF_NAME"; why="version tag $REF_NAME was pushed" ;;
		push:refs/heads/master)
			case "${HEAD_COMMIT_MESSAGE:-}" in
				'Release '*) requested=true; tag="$expected"; why="commit on master starts with 'Release '" ;;
			esac ;;
		workflow_dispatch:*)
			if truthy "${INPUT_PUBLISH_RELEASE:-}"; then requested=true; tag="$expected"; why="manual run with publish_release=true"; fi ;;
	esac
	[ "$requested" = true ] || tag="$expected"
	if [ "$requested" = true ] || truthy "${INPUT_VALIDATE_RELEASE_NOTES:-}"; then validate=true; fi

	# Whether the real signing key may be used for this execution. A release
	# that is requested without the secret configured is BLOCKED once, in the
	# release gate, while every architecture still builds and verifies with
	# an ephemeral test key (instead of 30 jobs failing with the same error).
	local sign=false
	if [ "$requested" = true ] && truthy "${HAVE_RELEASE_KEY:-}"; then sign=true; fi

	output release_requested "$requested"
	output release_tag "$tag"
	output validate_notes "$validate"
	output release_signing "$sign"
	head_table "Execution plan"
	row INFO "trigger" "$EVENT on $REF"
	row INFO "version in tree" "$expected"
	if [ "$requested" = true ]; then
		row INFO "release requested" "yes — $why"
		if [ "$sign" = true ]; then
			row INFO "package signing" "release key (ZGZ_RELEASE_APK_KEY) will be used"
		else
			row BLOCKED "package signing" "ZGZ_RELEASE_APK_KEY secret is not configured: packages are built with an ephemeral test key and publication will be BLOCKED by the release gate"
		fi
	else
		row "RELEASE NOT REQUESTED" "release" "NO RELEASE REQUESTED — Build and testing only."
	fi
}

# ---------------------------------------------------------------- cancel
# Superseded-run cancellation is meaningful only for pushes to master.
cmd_cancel() {
	head_table "Superseded-build cancellation"
	if [ "$EVENT" != push ] || [ "$REF" != refs/heads/master ]; then
		row "NOT APPLICABLE" "cancel superseded builds" "only pushes to master cancel older runs; this is $EVENT on $REF, so nothing is cancelled"
		return 0
	fi
	local ids id n=0 failed=0
	ids="$("$GH" api "repos/$REPO/actions/runs?branch=master&event=push&status=in_progress&per_page=100" \
		--jq '.workflow_runs[] | select(.path == ".github/workflows/release.yml") | select(.head_sha != "'"$SHA"'") | .id')" || {
		row FAILED "cancel superseded builds" "could not list in-progress runs"; return 1; }
	for id in $ids; do
		[ "$id" -lt "$RUN_ID" ] || continue
		if "$GH" api --method POST "repos/$REPO/actions/runs/$id/cancel" >/dev/null 2>&1; then
			n=$((n + 1)); echo "cancelled run $id"
		else
			failed=$((failed + 1)); echo "::warning::could not cancel run $id (already finished?)"
		fi
	done
	row PASSED "cancel superseded builds" "$n older master run(s) cancelled, $failed could not be cancelled"
}

# ---------------------------------------------------------------- notes
cmd_notes() {
	head_table "Persian and English release notes"
	if ! truthy "${PLAN_VALIDATE_NOTES:-}"; then
		row "NOT APPLICABLE" "release notes validation" "NOT APPLICABLE — This is a test-only execution."
		return 0
	fi
	local tag="${PLAN_TAG:?missing plan tag}" err
	err="$(mktemp)"
	if sh build/release-notes.sh "$tag" > /dev/null 2> "$err"; then
		row PASSED "release notes for $tag" "both .fa.md and .en.md exist, are non-empty and were assembled"
	else
		row FAILED "release notes for $tag" "$(tr '\n' ' ' < "$err")"
		cat "$err" >&2
		return 1
	fi
}

# ---------------------------------------------------------------- decide
# The release gate: publishing is allowed only when it was asked for AND every
# prerequisite genuinely succeeded. It never publishes by itself.
cmd_decide() {
	head_table "Release decision"
	if ! truthy "${PLAN_RELEASE_REQUESTED:-}"; then
		output status "RELEASE NOT REQUESTED"; output publish false; output reason "NO RELEASE REQUESTED — Build and testing only."
		row "RELEASE NOT REQUESTED" "publication" "NO RELEASE REQUESTED — Build and testing only."
		return 0
	fi
	local tag="${PLAN_TAG:?}" expected blockers=() res name err
	expected="$(version_tag)" || blockers+=("version information unreadable")

	truthy "${HAVE_RELEASE_KEY:-}" || blockers+=("the ZGZ_RELEASE_APK_KEY repository secret is not configured (Settings > Secrets and variables > Actions); packages were signed with an ephemeral test key and cannot be published. One-time fix: run 'sh tools/make-release-key.sh', store the private key with 'gh secret set ZGZ_RELEASE_APK_KEY', commit build/keys/zirgozar.pem (see docs/CI_CD.md)")
	[ "$tag" = "${expected:-}" ] || blockers+=("tag $tag does not match the version in the tree (${expected:-unknown})")
	case "$tag" in v[0-9]*-r[0-9]*) : ;; *) blockers+=("tag '$tag' is not of the form vX.Y.Z-rN") ;; esac

	if [ "$EVENT" = workflow_dispatch ]; then
		case "$REF" in refs/heads/master|refs/tags/v*) : ;; *) blockers+=("manual publication is only allowed from master or a version tag, not $REF") ;; esac
	fi

	for pair in "test:${RES_TEST:-}" "security:${RES_SECURITY:-}" "live-smoke:${RES_LIVE_SMOKE:-}" "build (all architectures):${RES_BUILD:-}"; do
		name="${pair%%:*}"; res="${pair#*:}"
		[ "$res" = success ] || blockers+=("required job '$name' is '${res:-not run}', not success")
	done

	# duplicate-tag prevention
	err="$(mktemp)"
	if "$GH" api "repos/$REPO/releases/tags/$tag" > /dev/null 2> "$err"; then
		truthy "${INPUT_OVERWRITE_EXISTING:-}" || blockers+=("a release for $tag already exists (re-run manually with overwrite_existing=true to replace it)")
	elif ! grep -qE '404|Not Found' "$err"; then
		blockers+=("could not determine whether release $tag exists: $(head -c 200 "$err")")
	fi

	# real validation of the actual notes, not a pretend one
	if ! sh build/release-notes.sh "$tag" > /dev/null 2> "$err"; then
		blockers+=("release notes invalid: $(tr '\n' ' ' < "$err")")
	fi

	if [ "${#blockers[@]}" -gt 0 ]; then
		output status BLOCKED; output publish false
		output reason "$(printf '%s; ' "${blockers[@]}")"
		local b; for b in "${blockers[@]}"; do row BLOCKED "publication of $tag" "$b"; echo "::error::$b"; done
		return 1
	fi
	output status "PUBLISH ALLOWED"; output publish true; output reason "all prerequisites passed"
	row PASSED "publication of $tag" "ALLOWED — tests, live-smoke and every architecture build succeeded; version, tag and Persian/English notes are valid"
}

case "${1:-}" in
	plan) cmd_plan ;; cancel) cmd_cancel ;; notes) cmd_notes ;; decide) cmd_decide ;;
	*) echo "usage: $0 plan|cancel|notes|decide" >&2; exit 2 ;;
esac
