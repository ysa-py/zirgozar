#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT HUP INT TERM
mkdir -p "$TMP/etc" "$TMP/run"
export ZGZ_LIB="$ROOT/package/zirgozar/files" ZGZ_ETC="$TMP/etc" ZGZ_RUN="$TMP/run" ZGZ_LKG_DIR="$TMP/lkg"
LKG="$ZGZ_LIB/zgz-lkg"
printf '%s\n' '{"route":"old"}' > "$ZGZ_ETC/best.json"
printf '%s\n' 'tag=old' > "$ZGZ_ETC/best.meta"
printf '%s\n' '{"bridge":"old"}' > "$ZGZ_ETC/bridge.json"
old="$(cat "$ZGZ_ETC/best.json" "$ZGZ_ETC/bridge.json" | sha256sum | cut -d' ' -f1)"
ZGZ_LKG_NOW=100 "$LKG" mark "$old" >/dev/null
printf '%s\n' '{"route":"new"}' > "$ZGZ_ETC/best.json"
printf '%s\n' 'tag=new' > "$ZGZ_ETC/best.meta"
printf '%s\n' '{"bridge":"new"}' > "$ZGZ_ETC/bridge.json"
new="$(cat "$ZGZ_ETC/best.json" "$ZGZ_ETC/bridge.json" | sha256sum | cut -d' ' -f1)"
ZGZ_LKG_NOW=110 "$LKG" observe "$new" 0 | grep -q '"restore":false'
ZGZ_LKG_NOW=289 "$LKG" observe "$new" 0 | grep -q '"restore":false'
ZGZ_LKG_NOW=290 "$LKG" observe "$new" 0 | grep -q '"restore":true'
ZGZ_LKG_NOW=291 "$LKG" observe "$new" 0 | grep -q '"restore":false'
"$LKG" restore
[ "$(cat "$ZGZ_ETC/best.json")" = '{"route":"old"}' ]
[ "$(cat "$ZGZ_ETC/best.meta")" = 'tag=old' ]
[ "$(cat "$ZGZ_ETC/bridge.json")" = '{"bridge":"old"}' ]
[ "$(stat -c %a "$ZGZ_ETC/best.json")" = 600 ]
[ "$(stat -c %a "$ZGZ_LKG_DIR")" = 700 ]
"$ZGZ_LIB/zgz-doctor" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["ok"] and d["config_present"] and d["meta_present"]'
printf '%s\n' 'LKG: snapshot, 180-second boundary, one-shot restore and doctor passed'
mkdir -p "$TMP/target"
ln -s "$TMP/target" "$TMP/link"
if ZGZ_LKG_DIR="$TMP/link/lkg" "$LKG" status >/dev/null 2>&1; then
	printf '%s\n' 'LKG followed a symlink ancestor' >&2; exit 1
fi
[ ! -e "$TMP/target/lkg" ]
mkdir -p "$TMP/unsafe"
chmod 777 "$TMP/unsafe"
if ZGZ_LKG_DIR="$TMP/unsafe" "$LKG" status >/dev/null 2>&1; then
	printf '%s\n' 'LKG accepted a writable state directory' >&2; exit 1
fi
printf '%s\n' 'LKG: symlink ancestors and writable state directories refused'
mkdir -p "$TMP/owned" "$TMP/bin"
chmod 700 "$TMP/owned"
printf '#!/bin/sh\nprintf "999999\\n"\n' > "$TMP/bin/id"
chmod 755 "$TMP/bin/id"
if PATH="$TMP/bin:$PATH" ZGZ_LKG_DIR="$TMP/owned" "$LKG" status >/dev/null 2>&1; then
	printf '%s\n' 'LKG accepted a directory owned by another UID' >&2; exit 1
fi
mkdir -p "$TMP/ancestor" "$TMP/ancestor/state"
chmod 777 "$TMP/ancestor"
if ZGZ_LKG_DIR="$TMP/ancestor/state" "$LKG" status >/dev/null 2>&1; then
	printf '%s\n' 'LKG accepted a writable nonsticky ancestor' >&2; exit 1
fi
printf '%s\n' 'LKG: wrong owner and writable nonsticky ancestor refused'
if [ -n "${ZGZ_BRAIN_BIN:-}" ] && [ -x "$ZGZ_BRAIN_BIN" ]; then
	mkdir -p "$TMP/brain-bin"
	printf '#!/bin/sh\ncase "$3" in zirgozar.config.brain_enabled) printf "1\\n" ;; *) exit 1 ;; esac\n' > "$TMP/brain-bin/uci"
	chmod 755 "$TMP/brain-bin/uci"
	PATH="$TMP/brain-bin:$PATH" ZGZ_LKG_DIR="$TMP/rust-lkg" ZGZ_LKG_NOW=100 "$LKG" mark "$old" >/dev/null
	printf '%s\n' '{"route":"new"}' > "$ZGZ_ETC/best.json"
	printf '%s\n' 'tag=new' > "$ZGZ_ETC/best.meta"
	printf '%s\n' '{"bridge":"new"}' > "$ZGZ_ETC/bridge.json"
	PATH="$TMP/brain-bin:$PATH" ZGZ_LKG_DIR="$TMP/rust-lkg" ZGZ_LKG_NOW=110 "$LKG" observe "$new" 0 | grep -q '"restore":false'
	PATH="$TMP/brain-bin:$PATH" ZGZ_LKG_DIR="$TMP/rust-lkg" ZGZ_LKG_NOW=290 "$LKG" observe "$new" 0 | grep -q '"restore":true'
	PATH="$TMP/brain-bin:$PATH" ZGZ_LKG_DIR="$TMP/rust-lkg" "$LKG" restore
	[ "$(cat "$ZGZ_ETC/best.json")" = '{"route":"old"}' ]
	PATH="$TMP/brain-bin:$PATH" ZGZ_LKG_DIR="$TMP/rust-lkg" "$ZGZ_LIB/zgz-doctor" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["brain"]["available"] and d["brain"]["enabled"] and d["brain"]["result"]["ok"]'
	printf '%s\n' 'LKG: optional Rust state and doctor integration passed'
fi
