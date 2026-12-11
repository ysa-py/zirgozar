#!/bin/sh
#
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 dreamboxone <https://t.me/routekernel1>
# Part of Zirgozar - https://github.com/dreamboxone/zirgozar
#
# The wait that ends the profile start.
#
# Two things were wrong with it and neither was visible in a log: a refusal
# from the port allocator - the range is spent, the manifest cannot be
# written - was indistinguishable from a worker that was slow to bind, so the
# router waited four minutes and then blamed the workers; and the wait did not
# look at the main switch, so a start cancelled during those four minutes ran
# its full course and reported a failed tunnel the user had already stopped.
#
# Run as: sh test/test-profile-start.sh

. "$(dirname "$0")/rig.sh"
rig_setup
. "$ZGZ_LIB/zgz-common.sh"

# The shipped functions, extracted by name rather than copied.
eval "$(sed -n '/^listening() {/,/^}/p; /^switched_off() {/p; /^abandon_start() {/,/^}/p; /^profile_route_ports() {/,/^}/p; /^profile_alloc_reason() {/,/^}/p; /^profile_wait_ready() {/,/^}/p; /^start_failed() {/,/^}/p' \
	"$RIG_SRC/package/zirgozar/files/zirgozar.init")"

# shellcheck disable=SC2034 # used by the sourced scripts / test rig
RULES="$RIG/bin/rules"
# shellcheck disable=SC2034 # used by the sourced scripts / test rig
DNS="$RIG/bin/dns"
for helper in rules dns stats; do
	printf '#!/bin/sh\nprintf "%%s %%s\\n" "%s" "$*" >> "%s/actions"\n' "$helper" "$ZGZ_RUN" > "$RIG/bin/$helper"
	chmod +x "$RIG/bin/$helper"
done
: > "$ZGZ_RUN/actions"

log() { printf '%s\n' "$*" >> "$ZGZ_RUN/log"; }
say_status() { printf '%s\n' "$1" > "$ZGZ_STATUS"; }
say_message() { printf '%s\n' "$*" > "$ZGZ_MESSAGE"; }
: > "$ZGZ_RUN/ticks"
sleep() { echo tick >> "$ZGZ_RUN/ticks"; }

# A stand-in allocator. It answers as the real one does: rows on stdout, the
# reason for a refusal on stderr and nothing else.
allocator() { # the reason it gives lives in $ALLOC, read when it runs
	cat > "$ZGZ_LIB/zgz-profile" <<'STUB'
#!/bin/sh
echo "$*" >> "$ZGZ_RUN/alloc-calls"
case "$1" in
	routes)
		case "$ALLOC" in
			refuse) echo 'no free port in 15000-15040' >&2; exit 1 ;;
			one) printf 'p-main\tc-a\t15001\t1\tmain\tnone\n' ; exit 0 ;;
			two) printf 'p-main\tc-a\t15001\t1\tmain\tnone\np-app\tc-b\t15011\t1\tapp_exit\tnone\n' ; exit 0 ;;
			silent) exit 1 ;;
		esac ;;
esac
exit 0
STUB
	chmod +x "$ZGZ_LIB/zgz-profile"
}

# /proc/net/tcp as port_in_use reads it: a listening socket is state 0A.
procnet() { # hex ports...
	: > "$RIG/run/tcp"; : > "$RIG/run/tcp6"
	for hp in "$@"; do
		printf '   1: 0100007F:%s 00000000:0000 0A 00000000:00000000 00:00000000 00000000     0        0 1 1 0000000000000000 100 0 0 10 0\n' "$hp" >> "$RIG/run/tcp"
	done
	ZGZ_PROC_NET="$RIG/run"
	export ZGZ_PROC_NET
}
ticks() { wc -l < "$ZGZ_RUN/ticks" | tr -d ' '; }
reset() { : > "$ZGZ_RUN/ticks"; : > "$ZGZ_RUN/alloc-calls"; : > "$ZGZ_RUN/log"; rm -f "$ZGZ_MESSAGE" "$ZGZ_STATUS"; rig_set enabled 1; }

echo "== the allocator refused"
allocator; ALLOC=refuse; export ALLOC
reset; procnet
profile_wait_ready 240; rc=$?
check "$rc" 2 'a spent port range is not a slow worker'
check "$(ticks)" 0 'and it is reported without waiting a single second'
case "$(cat "$ZGZ_RUN/alloc-calls")" in
	*"routes"*) ok 'the allocator was asked, once' ;;
	*) bad 'the allocator was not asked' ;;
esac
check "$(grep -c . "$ZGZ_RUN/alloc-calls")" 1 'exactly once'
check "$(profile_alloc_reason)" 'no free port in 15000-15040' 'the reason the allocator gave is carried to the caller'

echo "== an allocator that says nothing at all"
ALLOC=silent
reset
profile_wait_ready 240; rc=$?
check "$rc" 2 'silence is still a refusal, not four minutes' 
check "$(profile_alloc_reason)" 'zgz-profile routes printed nothing' 'and the empty reason is named for what it is'

echo "== the first listener is already up"
ALLOC=one
reset; procnet 3A99
profile_wait_ready 240; rc=$?
check "$rc" 0 'a listening port ends the wait'
check "$(ticks)" 0 'without sleeping'

echo "== the first listener is not the only one that counts"
ALLOC=two
reset; procnet 3AA3
profile_wait_ready 240; rc=$?
check "$rc" 0 'the second route (15011) is enough on its own'

echo "== nothing ever listens"
ALLOC=one
reset; procnet
profile_wait_ready 3; rc=$?
check "$rc" 1 'a worker that never binds is a timeout'
check "$(ticks)" 3 'and the limit is honoured exactly'
reset; procnet
profile_wait_ready 1; rc=$?
check "$rc" 1 'a one interval limit gives up after one'
check "$(ticks)" 1 'one tick'

echo "== the main switch goes off during the wait"
ALLOC=one
reset; procnet
sleep() { echo tick >> "$ZGZ_RUN/ticks"; rig_set enabled 0; }
profile_wait_ready 240; rc=$?
check "$rc" 3 'a cancelled start is not a failure'
check "$(ticks)" 1 'and it stops at the next interval, not at four minutes'
sleep() { echo tick >> "$ZGZ_RUN/ticks"; }

echo "== a switch already off before the wait began"
reset; rig_set enabled 0; : > "$ZGZ_RUN/ticks"
profile_wait_ready 240; rc=$?
check "$rc" 3 'returns immediately'
check "$(ticks)" 0 'without sleeping'

echo "== the caller says which of the three it hit"
INIT="$RIG_SRC/package/zirgozar/files/zirgozar.init"
grep -q 'profile_wait_ready 240 || _pr=\$?' "$INIT" && ok 'the start uses the function rather than its own loop' || bad 'the start still has its own wait loop'
grep -q '_pr" = 2' "$INIT" && ok 'the refusal has its own branch' || bad 'the refusal is not distinguished'
grep -q '_pr" = 3' "$INIT" && ok 'a cancelled start takes the abandon path' || bad 'a cancelled start is not distinguished'
if grep -q 'could be allocated' "$INIT"; then ok 'the refusal is reported as an allocation failure'; else bad 'the message does not name the allocation'; fi
# The four-minute wording must survive only on the timeout branch: it is the
# wrong thing to say when there was never a port to bind.
_pw="$(sed -n '/_pr" = 2/,/_pr" != 0/p' "$INIT")"
case "$_pw" in
	*"within four minutes"*) bad 'the allocation branch blames the workers' ;;
	*) ok 'the allocation branch does not blame the workers' ;;
esac

rig_report
