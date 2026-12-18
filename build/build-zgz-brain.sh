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
# aarch64 and armv7 musl use the self-contained libc shipped with rustup and
# need rust-lld (the host GNU ld rejects the aarch64 flags). riscv64 musl does
# not ship a self-contained libc, so it needs an external cross C toolchain;
# without one the optional binary is skipped instead of breaking the package.
case "$triple" in
	aarch64-*|armv7-*)
		RUSTFLAGS="${RUSTFLAGS:+$RUSTFLAGS }-C linker=rust-lld"
		export RUSTFLAGS
		;;
	riscv64*)
		if command -v riscv64-linux-musl-gcc >/dev/null 2>&1; then
			CARGO_TARGET_RISCV64GC_UNKNOWN_LINUX_MUSL_LINKER=riscv64-linux-musl-gcc
			export CARGO_TARGET_RISCV64GC_UNKNOWN_LINUX_MUSL_LINKER
		elif command -v riscv64-linux-gnu-gcc >/dev/null 2>&1; then
			CARGO_TARGET_RISCV64GC_UNKNOWN_LINUX_MUSL_LINKER=riscv64-linux-gnu-gcc
			export CARGO_TARGET_RISCV64GC_UNKNOWN_LINUX_MUSL_LINKER
		else
			echo "zgz-brain: skipping $target (no riscv64 cross C toolchain for musl linking; optional binary omitted)" >&2
			exit 0
		fi
		;;
esac
if command -v rustup >/dev/null 2>&1; then
	rustup target add "$triple" >/dev/null 2>&1 || true
fi
mkdir -p "$root/prebuilt/$target"
cd "$root/zgz-brain"
cargo build --release --locked --target "$triple"
install -m 0755 "target/$triple/release/zgz-brain" "$root/prebuilt/$target/zgz-brain"
echo "zgz-brain: built $target ($triple) -> prebuilt/$target/zgz-brain"
