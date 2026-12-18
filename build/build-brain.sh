#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 dreamboxone <https://t.me/routekernel1>
# Build the optional zgz-brain Rust helper for one OpenWrt architecture into
# prebuilt/<arch>/zgz-brain, the path package staging reads.
#
# The helper is static musl. Cross-linking goes through `zig cc` from the
# ziglang wheel, which the CI workflow installs at a pinned version, so the
# runner's own C toolchain (x86 only) is not needed for ARM targets.
#
# usage: build-brain.sh [ARCH]   (default x86_64)
# environment: ZGZ_ZIG_PYTHON - interpreter that has ziglang installed
#              (default: python3)
set -eu
root="$(cd "$(dirname "$0")/.." && pwd)"
arch="${1:-x86_64}"
case "$arch" in
	x86_64) target=x86_64-unknown-linux-musl; zig=x86_64-linux-musl ;;
	arm_cortex-a7_neon-vfpv4) target=armv7-unknown-linux-musleabi; zig=arm-linux-musleabi ;;
	aarch64_cortex-a53) target=aarch64-unknown-linux-musl; zig=aarch64-linux-musl ;;
	*) echo "unsupported optional Rust target: $arch" >&2; exit 1 ;;
esac
python="${ZGZ_ZIG_PYTHON:-python3}"
if ! "$python" -m ziglang version >/dev/null 2>&1; then
	echo "ziglang is not installed for $python (set ZGZ_ZIG_PYTHON)" >&2
	exit 1
fi

# Cargo wants a linker per target: a wrapper that runs `zig cc` for it.
wrapper_dir="$root/tools/zgz-brain/target/zig-linkers"
mkdir -p "$wrapper_dir"
# rustc passes its own musl startup objects. zig cc supplies its own, and
# passing both fails with "duplicate symbol: _start", so the wrapper drops
# rustc's copies from the argument list before handing over to zig.
wrapper="$wrapper_dir/$zig-cc"
cat > "$wrapper" <<WRAP
#!/bin/sh
n=\$#
i=0
while [ \$i -lt \$n ]; do
	a=\$1; shift; i=\$((i + 1))
	case "\$a" in
		*/rcrt1.o|*/crt1.o|*/crti.o|*/crtn.o|*/crtbegin.o|*/crtbeginS.o|*/crtend.o|*/crtendS.o) continue ;;
	esac
	set -- "\$@" "\$a"
done
exec "$python" -m ziglang cc -target $zig "\$@"
WRAP
chmod 755 "$wrapper"
env_name="CARGO_TARGET_$(printf '%s' "$target" | tr 'a-z-' 'A-Z_')_LINKER"

cd "$root/tools/zgz-brain"
env "$env_name=$wrapper" cargo build --release --offline --locked --target "$target"

built="$root/tools/zgz-brain/target/$target/release/zgz-brain"
[ -s "$built" ] || { echo "build produced no zgz-brain for $target" >&2; exit 1; }
mkdir -p "$root/prebuilt/$arch"
install -m 0755 "$built" "$root/prebuilt/$arch/zgz-brain"
echo "built prebuilt/$arch/zgz-brain ($target)"
