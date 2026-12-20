#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Regression test for the relocatable OpenWrt SDK apk-tools runtime bundle.
set -eu
ROOT="$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT HUP INT TERM
HOST="$TMP/sdk/staging_dir/host"
OUT="$TMP/artifact"
mkdir -p "$HOST/bin" "$HOST/lib"
cat > "$HOST/bin/apk" <<'WRAPPER'
#!/bin/sh
set -eu
dir="$(dirname "$0")"
test -x "$dir/.apk.bin"
test -s "$dir/../lib/runas.so"
test -x "$dir/../lib/ld-linux-x86-64.so.2"
exec "$dir/.apk.bin" "$@"
WRAPPER
cat > "$HOST/bin/.apk.bin" <<'APK'
#!/bin/sh
printf 'apk-tools test-runtime 3.0.5\n'
APK
cat > "$HOST/lib/ld-linux-x86-64.so.2" <<'LOADER'
#!/bin/sh
exit 0
LOADER
printf 'test runas library\n' > "$HOST/lib/runas.so"
printf 'transitive dependency\n' > "$HOST/lib/libfixture.so.1"
ln -s libfixture.so.1 "$HOST/lib/libfixture.so"
chmod 0755 "$HOST/bin/apk" "$HOST/bin/.apk.bin" "$HOST/lib/ld-linux-x86-64.so.2"
env -u TMPDIR sh "$ROOT/build/package-host-apk-tool.sh" "$HOST" "$OUT" fixture-sdk.tar.zst deadbeef
test -s "$OUT/apk-tool-runtime.tar.gz"
test -s "$OUT/apk-tool-runtime.tar.gz.sha256"
test -s "$OUT/source.txt"
(cd "$OUT" && sha256sum --check apk-tool-runtime.tar.gz.sha256)
mkdir -p "$TMP/relocated"
tar -xzf "$OUT/apk-tool-runtime.tar.gz" -C "$TMP/relocated"
test -x "$TMP/relocated/bin/apk"
test -x "$TMP/relocated/bin/.apk.bin"
test -s "$TMP/relocated/lib/runas.so"
test -x "$TMP/relocated/lib/ld-linux-x86-64.so.2"
test -L "$TMP/relocated/lib/libfixture.so"
version="$("$TMP/relocated/bin/apk" --version)"
[ "$version" = "apk-tools test-runtime 3.0.5" ]
grep -Fx 'SDK file: fixture-sdk.tar.zst' "$OUT/source.txt"
grep -Fx 'SDK SHA-256: deadbeef' "$OUT/source.txt"
printf 'PASS: relocatable apk wrapper, implementation, loader, preload and library symlinks survive artifact packaging\n'
