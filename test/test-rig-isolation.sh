#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
. "$(dirname "$0")/rig.sh"
rig_setup
. "$ZGZ_LIB/zgz-common.sh"
case "$ZGZ_LOG" in
	"$RIG"/run/*) ok 'the test log is scoped to this private rig' ;;
	*) bad "test log escaped the rig: $ZGZ_LOG" ;;
esac
log 'isolated log sentinel'
if [ -s "$ZGZ_LOG" ] && grep -q 'isolated log sentinel' "$ZGZ_LOG"; then
	ok 'test logging is writable without touching the global router log'
else
	bad 'test log was not written inside the rig'
fi
rig_report
