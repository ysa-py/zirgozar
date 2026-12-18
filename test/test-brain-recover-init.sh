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
	ZGZ_BRAIN_BIN="$T/bin" ZGZ_BRAIN_CONFIG="$T/config" ZGZ_BRAIN_STATE_DIR="$T/state" \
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
run_boot
check "successful recovery result is recorded" [ "$(status_value result)" = "ROLLBACK_VERIFIED" ]
check "successful recovery exit code is zero" [ "$(status_value exit_code)" = "0" ]

# Failed recovery records exit code and never stores stderr or stdout secrets.
printf '#!/bin/sh\necho "{\\"result\\":\\"failed\\",\\"secret\\":\\"ghp_supersecrettoken0123456789\\"}"\necho "ghp_supersecrettoken0123456789" >&2\nexit 7\n' >"$T/bin"
run_boot
check "failed recovery exit code is preserved" [ "$(status_value exit_code)" = "7" ]
check "failed recovery result is classified" [ "$(status_value result)" = "failed" ]
check "failed recovery detail is classified" [ "$(status_value detail)" = "recovery_failed" ]
check "no secret leaks into recovery status" sh -c "! grep -q 'supersecret' '$T/state/recovery-status.json'"

# Corrupt journal-style output still records a failed bounded result and
# repeated boot overwrites the status without leaving temp files.
printf '#!/bin/sh\necho "not json"\nexit 1\n' >"$T/bin"
run_boot
run_boot
check "repeated boot keeps a valid status" python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$T/state/recovery-status.json"
check "repeated boot leaves no temp files" sh -c "test -z \"\$(ls -A '$T/state' | grep '^\\.recovery')\""

# A symlinked state directory is refused without writing through the link.
rm -rf "$T/state" "$T/real"
mkdir "$T/real"
ln -s "$T/real" "$T/state"
run_boot
check "symlinked state directory is not written through" [ ! -e "$T/real/recovery-status.json" ]

if [ "$fail" -ne 0 ]; then
	echo "brain recover init: FAILED"
	exit 1
fi
echo "brain recover init: all checks passed"
