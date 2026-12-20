#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
set -eu

ROOT="$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)"
RPC="$ROOT/package/zirgozar/files/luci.zirgozar"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/zirgozar-gt-uci.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT HUP INT TERM

mkdir -p "$TMP/bin" "$TMP/etc/config"
CONFIG="$TMP/etc/config/zirgozar_gt_rotate"
printf '%s\n' 'existing=secret' > "$CONFIG"
chmod 0644 "$CONFIG"

# Extract only the two pure shell helpers from the actual rpcd backend.
sed -n -e '/^gt_secure_config() {/,/^}/p' -e '/^gt_commit_config() {/,/^}/p' "$RPC" > "$TMP/helpers.sh"
[ -s "$TMP/helpers.sh" ] || { echo "missing secure UCI helpers"; exit 1; }

cat > "$TMP/bin/uci" <<'UCI'
#!/bin/sh
[ "$1" = "-q" ] && shift
[ "$1" = "commit" ] || exit 2
# Simulate UCI rewriting the committed file with its ordinary default mode.
printf '%s\n' 'committed=secret' > "$GT_CONFIG_FILE"
chmod 0644 "$GT_CONFIG_FILE"
UCI
chmod 0755 "$TMP/bin/uci"

(
	GT_CONFIG=zirgozar_gt_rotate
	GT_CONFIG_FILE="$CONFIG"
	PATH="$TMP/bin:$PATH"
	export GT_CONFIG GT_CONFIG_FILE PATH
	. "$TMP/helpers.sh"
	gt_commit_config
)

MODE="$(ls -ld "$CONFIG" | awk '{print $1}')"
[ "$MODE" = "-rw-------" ] || {
	echo "secure commit returned with mode $MODE, expected -rw-------"
	exit 1
}
[ "$(cat "$CONFIG")" = "committed=secret" ]

# A symlinked config must never be chmod'd through to its target.
TARGET="$TMP/target"
LINK="$TMP/link"
printf '%s\n' 'target=untouched' > "$TARGET"
chmod 0644 "$TARGET"
ln -s "$TARGET" "$LINK"
if (
	GT_CONFIG=zirgozar_gt_rotate
	GT_CONFIG_FILE="$LINK"
	PATH="$TMP/bin:$PATH"
	export GT_CONFIG GT_CONFIG_FILE PATH
	. "$TMP/helpers.sh"
	gt_secure_config
); then
	echo "secure helper accepted a symlinked UCI config"
	exit 1
fi
TARGET_MODE="$(ls -ld "$TARGET" | awk '{print $1}')"
[ "$TARGET_MODE" = "-rw-r--r--" ] || {
	echo "secure helper changed symlink target mode to $TARGET_MODE"
	exit 1
}

# Commit failures must propagate rather than being reported as success.
cat > "$TMP/bin/uci" <<'UCI_FAIL'
#!/bin/sh
exit 9
UCI_FAIL
chmod 0755 "$TMP/bin/uci"
if (
	GT_CONFIG=zirgozar_gt_rotate
	GT_CONFIG_FILE="$CONFIG"
	PATH="$TMP/bin:$PATH"
	export GT_CONFIG GT_CONFIG_FILE PATH
	. "$TMP/helpers.sh"
	gt_commit_config
); then
	echo "secure commit wrapper swallowed a failed UCI commit"
	exit 1
fi

echo "PASS: every GitHub rotation UCI commit is re-secured to 0600; symlinks and commit failures fail closed"
