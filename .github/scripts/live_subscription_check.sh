#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
#
# INFORMATIONAL check of the public subscription list. It reads what the world
# publishes today, which a fixture cannot, but it depends on somebody else's
# data, so its verdict is never a release gate. The deterministic gates are the
# fixture suites (test-xray-merge-mask.sh, test-finalmask-check.sh,
# test-patterniha.sh, test-config*.sh ...), which run as mandatory steps
# before this one.
#
# Every entry is offered to the OFFICIAL core first. Entries it refuses with
# "unknown config id: merge" use the FinalMask type that only Xray-patterniha
# 26.10.27+ implements; Zirgozar selects that core for them (find_xray), so
# those are re-tested against the PATTERNIHA core. The classification is:
#
#   accepted by official core                      -> compatible
#   merge mask, accepted by patterniha             -> EXPECTED (core selection)
#   merge mask, refused by patterniha too          -> EXTERNAL DATA PROBLEM
#   any other refusal                              -> EXTERNAL DATA PROBLEM
#
# usage: live_subscription_check.sh <official-xray> <patterniha-xray>
set -uo pipefail
OFFICIAL="${1:?official xray}"; PATTERN="${2:-}"
SUMMARY="${GITHUB_STEP_SUMMARY:-/dev/null}"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT

sub=$(awk -F"'" '/option url /{print $2; exit}' package/zirgozar/files/zirgozar.config)
echo "source: $sub"
curl -fsSL --proto '=https' --tlsv1.2 --retry 3 -o "$work/live.txt" "$sub" || { echo "::warning::the subscription could not be downloaded"; printf '\n### Live subscription check (informational)\n\n**NOT RUN** — the subscription source was unreachable.\n' >> "$SUMMARY"; exit 1; }
echo "lines: $(grep -c . "$work/live.txt")"
LC_ALL=C awk -f package/zirgozar/files/zgz-parse < "$work/live.txt" > "$work/live.tsv"
total=$(wc -l < "$work/live.tsv")
echo "parsed: $total servers"
[ "$total" -gt 0 ] || { echo "::warning::no servers parsed"; exit 1; }
cut -f3 "$work/live.tsv" | sort | uniq -c | sort -rn

have_pattern=false
if [ -n "$PATTERN" ] && [ -x "$PATTERN" ]; then have_pattern=true; echo "patterniha core: $("$PATTERN" version 2>&1 | sed -n 1p)"; fi

ok=0; skipped_proto=0; merge_total=0; merge_ok=0; merge_bad=0; other=0
: > "$work/problems.txt"
while IFS=$'\t' read -r _tag _label proto host port payload; do
	case "$proto" in hysteria2|tuic) skipped_proto=$((skipped_proto + 1)); continue ;; esac
	printf '{"log":{"loglevel":"none"},"outbounds":[%s]}' \
		"$(printf '%s' "$payload" | sed 's/^{/{"tag":"proxy",/')" > "$work/one.json"
	if "$OFFICIAL" run -test -config "$work/one.json" > "$work/one.err" 2>&1; then ok=$((ok + 1)); continue; fi
	if grep -q 'unknown config id: merge' "$work/one.err"; then
		merge_total=$((merge_total + 1))
		if [ "$have_pattern" = true ] && "$PATTERN" run -test -config "$work/one.json" > "$work/two.err" 2>&1; then
			merge_ok=$((merge_ok + 1))
		else
			merge_bad=$((merge_bad + 1))
			echo "$proto $host:$port merge-mask entry also refused by the patterniha core ($( [ "$have_pattern" = true ] && echo checked || echo 'core unavailable'))" >> "$work/problems.txt"
		fi
	else
		other=$((other + 1))
		{ echo "$proto $host:$port: $(tail -n 2 "$work/one.err" | tr '\n' ' ' | cut -c1-200)"; } >> "$work/problems.txt"
	fi
done < "$work/live.tsv"

checked=$((total - skipped_proto))
echo "official core accepted: $ok of $checked"
echo "merge-mask entries: $merge_total (patterniha accepts $merge_ok, refuses $merge_bad)"
echo "other refusals: $other"
[ ! -s "$work/problems.txt" ] || { echo "--- entries needing attention (external data):"; head -n 20 "$work/problems.txt"; }

{
	printf '\n### Live subscription check — INFORMATIONAL (external data, not a release gate)\n\n'
	printf '| Result | Count | Meaning |\n|---|---|---|\n'
	printf '| accepted by the official core | %s | compatible as published |\n' "$ok"
	printf '| FinalMask `merge`, accepted by Xray-patterniha | %s | **expected** — Zirgozar selects the patterniha core for these (`find_xray`) |\n' "$merge_ok"
	printf '| FinalMask `merge`, refused by patterniha too | %s | external-data problem (or patterniha core unavailable) |\n' "$merge_bad"
	printf '| any other refusal | %s | external-data problem |\n' "$other"
	printf '| not checked (hysteria2/tuic, other engine) | %s | — |\n\n' "$skipped_proto"
	printf 'Entries examined: %s. The official core refused %s of them; **%s of those %s are explained by the FinalMask type that only the patterniha core implements and are accepted by it**.\n\n' \
		"$checked" "$((merge_total + other))" "$merge_ok" "$((merge_total + other))"
	printf 'Deterministic application regressions are covered by the mandatory fixture suites (merge-mask core selection, FinalMask checks, patterniha extensions, config generation), which ran before this step and must pass for the job to succeed.\n'
} >> "$SUMMARY"

# informational: non-zero only so the step is visibly marked when external data is bad
[ "$merge_bad" -eq 0 ] && [ "$other" -eq 0 ]
