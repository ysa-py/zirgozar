#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Part of Zirgozar - https://github.com/dreamboxone/zirgozar
#
# Build the local adaptive engine (zgz-brain) as a static musl binary for the
# requested OpenWrt architecture. Only targets with a stable Rust musl std are
# built; other targets are skipped with a clear message (the package works
# without the optional binary). Never fakes a build for an unsupported target.
set -eu
root="$(cd "$(dirname "$0")/.." && pwd)"
target="${1:-x86_64}"
triple=''
case "$target" in
	x86_64) triple=x86_64-unknown-linux-musl ;;
	aarch64_*) triple=aarch64-unknown-linux-musl ;;
	arm_cortex-a7_neon-vfpv4|arm_cortex-a7) triple=armv7-unknown-linux-musleabihf ;;
	riscv64_*) triple=riscv64gc-unknown-linux-musl ;;
	*)
		echo "zgz-brain: skipping $target (no stable Rust musl target; optional binary omitted)" >&2
		exit 0
		;;
esac
if ! command -v cargo >/dev/null 2>&1; then
	echo "zgz-brain: skipping $target (cargo not installed)" >&2
	exit 0
fi
if command -v rustup >/dev/null 2>&1; then
	rustup target add "$triple" >/dev/null 2>&1 || true
fi
mkdir -p "$root/prebuilt/$target"
cd "$root/zgz-brain"
cargo build --release --locked --target "$triple"
install -m 0755 "target/$triple/release/zgz-brain" "$root/prebuilt/$target/zgz-brain"
echo "zgz-brain: built $target ($triple) -> prebuilt/$target/zgz-brain"
