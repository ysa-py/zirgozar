#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Host-side tests for the independent boot recovery init script. Overrides let
# this run without root or OpenWrt; real procd boot remains a separate blocker.
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
INIT="$ROOT/package/zirgozar/files/zirgozar-brain-recover.init"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fail=0

check() { # check <desc> <command...>
	_desc="$1"; shift
	if "$@"; then
		echo "  ok   - $_desc"
	else
		echo "  FAIL - $_desc"
		fail=1
	fi
}

run_boot() {
	ZGZ_BRAIN_BIN="${ZGZ_BRAIN_BIN:-$T/bin}" ZGZ_BRAIN_CONFIG="${ZGZ_BRAIN_CONFIG:-$T/config}" \
		ZGZ_BRAIN_STATE_DIR="${ZGZ_BRAIN_STATE_DIR:-$T/state}" \
		ZGZ_BRAIN_RECOVER_TIMEOUT="${ZGZ_BRAIN_RECOVER_TIMEOUT:-5}" \
		ZGZ_BRAIN_RECOVER_GRACE="${ZGZ_BRAIN_RECOVER_GRACE:-2}" \
		sh -c '. "$1"; boot' sh "$INIT"
}

status_value() { # status_value <key>
	python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get(sys.argv[2],""))' "$T/state/recovery-status.json" "$1" 2>/dev/null
}

# Missing binary: boot still succeeds and records a visible result.
run_boot
code=$?
check "missing binary does not fail boot" [ "$code" -eq 0 ]
check "missing binary is recorded" [ "$(status_value result)" = "skipped_no_binary" ]
check "status file is private" [ "$(stat -c %a "$T/state/recovery-status.json" 2>/dev/null)" = "600" ]

# Missing config is recorded too.
printf '#!/bin/sh\nexit 0\n' >"$T/bin"
chmod +x "$T/bin"
run_boot
check "missing config is recorded" [ "$(status_value result)" = "skipped_no_config" ]

# Successful recovery parses the result.
printf '#!/bin/sh\nprintf "{\\"result\\":\\"ROLLBACK_VERIFIED\\",\\"safe_mode\\":false}\\n"\nexit 0\n' >"$T/bin"
chmod +x "$T/bin"
: >"$T/config"
start=$(date +%s)
run_boot
elapsed=$(( $(date +%s) - start ))
check "successful recovery result is recorded" [ "$(status_value result)" = "ROLLBACK_VERIFIED" ]
check "successful recovery exit code is zero" [ "$(status_value exit_code)" = "0" ]
check "normal completion stops the watchdog promptly" [ "$elapsed" -le 3 ]

# Failed recovery records exit code and never stores stderr or stdout secrets.
printf '#!/bin/sh\necho "{\\"result\\":\\"failed\\",\\"secret\\":\\"ghp_supersecrettoken0123456789\\"}"\necho "ghp_supersecrettoken0123456789" >&2\nexit 7\n' >"$T/bin"
run_boot
check "failed recovery exit code is preserved" [ "$(status_value exit_code)" = "7" ]
check "failed recovery result is classified" [ "$(status_value result)" = "failed" ]
check "failed recovery detail is classified" [ "$(status_value detail)" = "recovery_failed" ]
check "no secret leaks into recovery status" sh -c "! grep -q 'supersecret' '$T/state/recovery-status.json'"

# Rollback failure is a normal nonzero failure and never stops boot.
printf '#!/bin/sh\necho "{\\"result\\":\\"ROLLBACK_FAILED\\"}"\nexit 9\n' >"$T/bin"
run_boot
check "rollback failure exit code is preserved" [ "$(status_value exit_code)" = "9" ]
check "rollback failure is classified" [ "$(status_value detail)" = "recovery_failed" ]

# Safe-mode recovery result is recorded.
printf '#!/bin/sh\necho "{\\"result\\":\\"SAFE_MODE\\"}"\nexit 0\n' >"$T/bin"
run_boot
check "safe-mode recovery result is recorded" [ "$(status_value result)" = "SAFE_MODE" ]

# Brain disabled in UCI has no effect on independent recovery: the script never
# reads brain.enabled and still runs the recovery pass.
printf 'option enabled 0\n' >"$T/config"
printf '#!/bin/sh\necho "{\\"result\\":\\"ROLLBACK_VERIFIED\\"}"\nexit 0\n' >"$T/bin"
run_boot
check "brain disabled still performs independent recovery" [ "$(status_value result)" = "ROLLBACK_VERIFIED" ]
: >"$T/config"

# Corrupt journal-style output still records a failed bounded result and
# repeated boot overwrites the status without leaving temp files.
printf '#!/bin/sh\necho "not json"\nexit 1\n' >"$T/bin"
run_boot
run_boot
check "repeated boot keeps a valid status" python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$T/state/recovery-status.json"
check "repeated boot leaves no temp files" sh -c "test -z \"\$(ls -A '$T/state' | grep '^\\\\.recovery')\""

# Recovery that exceeds its deadline and ignores SIGTERM is killed after the
# grace interval. The script must still return within a strict maximum.
printf '#!/bin/sh\ntrap "" TERM\nsleep 30\n' >"$T/bin"
start=$(date +%s)
ZGZ_BRAIN_RECOVER_TIMEOUT=1 ZGZ_BRAIN_RECOVER_GRACE=1 run_boot
code=$?
elapsed=$(( $(date +%s) - start ))
check "boot survives a hung recovery" [ "$code" -eq 0 ]
check "hung recovery is bounded by deadline plus grace" [ "$elapsed" -le 6 ]
check "hung recovery is recorded as timeout" [ "$(status_value detail)" = "recovery_timeout" ]
check "hung recovery is reported failed" [ "$(status_value result)" = "failed" ]
check "hung recovery is killed (137 or 143)" sh -c "rc=\$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get(\"exit_code\",0))' '$T/state/recovery-status.json'); [ \"\$rc\" = 137 ] || [ \"\$rc\" = 143 ]"

# A recovery process that exits on SIGTERM is also bounded and classified.
printf '#!/bin/sh\ntrap "exit 143" TERM\ni=0\nwhile [ "$i" -lt 30 ]; do sleep 1; i=$((i + 1)); done\n' >"$T/bin"
start=$(date +%s)
ZGZ_BRAIN_RECOVER_TIMEOUT=1 ZGZ_BRAIN_RECOVER_GRACE=3 run_boot
code=$?
elapsed=$(( $(date +%s) - start ))
check "SIGTERM-respecting recovery is bounded" sh -c "[ \"$code\" -eq 0 ] && [ \"$elapsed\" -le 5 ]"
check "SIGTERM timeout is classified" [ "$(status_value detail)" = "recovery_timeout" ]

# A symlinked state directory is refused without writing through the link.
rm -rf "$T/state" "$T/real"
mkdir "$T/real"
ln -s "$T/real" "$T/state"
run_boot
check "symlinked state directory is not written through" [ ! -e "$T/real/recovery-status.json" ]
rm -f "$T/state"

# A status path that cannot be created (state directory is a regular file) never
# stops boot and leaves no stray temp file.
: >"$T/state"
printf '#!/bin/sh\necho "{\\"result\\":\\"ROLLBACK_VERIFIED\\"}"\nexit 0\n' >"$T/bin"
run_boot
code=$?
check "status write failure does not fail boot" [ "$code" -eq 0 ]
check "status write failure leaves no temp files" sh -c "test -z \"\$(ls -A '$T' | grep 'recovery-status.tmp')\""
rm -f "$T/state"

if [ "$fail" -ne 0 ]; then
	echo "brain recover init: FAILED"
	exit 1
fi
echo "brain recover init: all checks passed"
