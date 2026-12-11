#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
. "$(dirname "$0")/rig.sh"
rig_setup
. "$RIG_SRC/build/packages.inc.sh"
# Space-bearing paths and a preexisting artifact exercise the actual helper.
mkdir -p "$RIG/package output"
artifact="$RIG/package output/test.apk"
printf 'previous\n' > "$artifact"
producer_fail() { printf 'partial\n'; return 23; }
producer_empty() { return 0; }
producer_ok() { printf 'complete\n'; }
rc=0
publish_archive "$artifact" producer_fail 2> "$RIG/error" || rc=$?
check "$rc" 23 'producer failure is propagated'
check "$(cat "$artifact")" previous 'a failed build preserves the old package'
check "$(find "$RIG/package output" -name '*.tmp.*' | wc -l | tr -d ' ')" 0 'failed build removes its temporary archive'
rc=0
publish_archive "$artifact" producer_empty 2> "$RIG/error" || rc=$?
check "$rc" 1 'empty successful output is not a package'
check "$(cat "$artifact")" previous 'empty output preserves the old package'
check "$(grep -c 'empty package output:' "$RIG/error")" 1 'empty output has a diagnostic'
rc=0
publish_archive "$artifact" producer_ok || rc=$?
check "$rc" 0 'complete output is published'
check "$(cat "$artifact")" complete 'new package replaces the old one'
check "$(stat -c '%a' "$artifact")" 644 'published package is readable by downloaders'
check "$(find "$RIG/package output" -name '*.tmp.*' | wc -l | tr -d ' ')" 0 'success leaves no temporary archive'
rm "$artifact"
rc=0
publish_archive "$artifact" producer_fail || rc=$?
check "$rc" 23 'a first build failure is propagated too'
if [ -e "$artifact" ]; then bad 'failed first build published a partial file'; else ok 'failed first build leaves no artifact'; fi
printf 'previous\n' > "$artifact"
rc=0
# Signal only the producer's immediate parent (the publication subshell).
cat > "$RIG/signal-producer" <<'SIGNAL'
#!/bin/sh
printf partial
kill -TERM "$PPID"
sleep 1
SIGNAL
chmod +x "$RIG/signal-producer"
publish_archive "$artifact" "$RIG/signal-producer" || rc=$?
check "$rc" 1 'interrupted producer cannot publish'
check "$(cat "$artifact")" previous 'interruption preserves the previous package'
check "$(find "$RIG/package output" -name '*.tmp.*' | wc -l | tr -d ' ')" 0 'interruption removes the temporary archive'
# Confirm both real builders use the tested helper, not the destructive path.
check "$(grep -c 'publish_archive "\$out"' "$RIG_SRC/build/build-apk.sh")" 1 'APK uses atomic publication'
check "$(grep -c 'publish_archive "\$out"' "$RIG_SRC/build/build-ipk.sh")" 1 'IPK uses atomic publication'
rig_report
