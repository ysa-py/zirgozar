#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Build a relocatable host apk-tools runtime from one verified OpenWrt SDK.
set -eu
if [ "$#" -ne 4 ]; then
  echo "usage: $0 SDK_STAGING_HOST_DIR OUTPUT_DIR SDK_ARCHIVE_NAME SDK_ARCHIVE_SHA256" >&2
  exit 2
fi
sdk_host=$1
output_dir=$2
sdk_archive=$3
sdk_sha256=$4
for rel in bin/apk bin/.apk.bin lib/ld-linux-x86-64.so.2 lib/runas.so; do
  [ -e "$sdk_host/$rel" ] || {
    echo "required OpenWrt host apk runtime file is missing: $sdk_host/$rel" >&2
    exit 1
  }
done
[ -x "$sdk_host/bin/apk" ] || { echo "OpenWrt apk wrapper is not executable" >&2; exit 1; }
[ -x "$sdk_host/bin/.apk.bin" ] || { echo "OpenWrt apk implementation is not executable" >&2; exit 1; }
[ -x "$sdk_host/lib/ld-linux-x86-64.so.2" ] || { echo "OpenWrt host dynamic loader is not executable" >&2; exit 1; }
mkdir -p "$output_dir"
tmp_base=/tmp
if [ -n "$TMPDIR" ]; then tmp_base=$TMPDIR; fi
stage="$(mktemp -d "$tmp_base/zirgozar-apk-runtime.XXXXXX")"
trap 'rm -rf "$stage"' EXIT HUP INT TERM
mkdir -p "$stage/bin" "$stage/lib"
install -m 0755 "$sdk_host/bin/apk" "$stage/bin/apk"
install -m 0755 "$sdk_host/bin/.apk.bin" "$stage/bin/.apk.bin"
# apk resolves the loader, preload and transitive libraries relative to bin/../lib.
# Preserve symlinks and modes from the verified SDK host runtime tree.
cp -a "$sdk_host/lib/." "$stage/lib/"
[ -s "$stage/lib/runas.so" ] || { echo "bundled runas.so is empty" >&2; exit 1; }
[ -x "$stage/lib/ld-linux-x86-64.so.2" ] || { echo "bundled dynamic loader is not executable" >&2; exit 1; }
# Prove the copied tool works after relocation, before publishing it.
"$stage/bin/apk" --version
archive="$output_dir/apk-tool-runtime.tar.gz"
tmp_archive="$archive.tmp"
rm -f "$tmp_archive"
tar -czf "$tmp_archive" -C "$stage" bin lib
mv "$tmp_archive" "$archive"
(
  cd "$output_dir"
  sha256sum apk-tool-runtime.tar.gz > apk-tool-runtime.tar.gz.sha256
)
{
  printf 'SDK file: %s\n' "$sdk_archive"
  printf 'SDK SHA-256: %s\n' "$sdk_sha256"
  printf 'Runtime layout: bin/apk + bin/.apk.bin + lib/* (SDK host runtime)\n'
  printf 'Archive SHA-256: '
  cut -d ' ' -f1 "$output_dir/apk-tool-runtime.tar.gz.sha256"
} > "$output_dir/source.txt"
(
  cd "$output_dir"
  sha256sum --check apk-tool-runtime.tar.gz.sha256
)
