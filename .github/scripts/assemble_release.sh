#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
#
# Lay the per-architecture build artifacts out as release assets and verify
# the result. Used by the release gate (on every run, so assembly is tested
# even when nothing is published) and by the publishing job (same code path).
#
#   assemble_release.sh <artifacts-dir> <release-dir>
set -euo pipefail
art="${1:?artifacts dir}"; rel="${2:?release dir}"
want_arches="$(sed -n 's/^[[:space:]]*openwrt_arch:[[:space:]]*//p' .github/workflows/release.yml | sort -u)"
[ -n "$want_arches" ] || { echo "::error::no architectures found in the workflow matrix"; exit 1; }

rm -rf "$rel"; mkdir -p "$rel"
missing=0
for arch in $want_arches; do
	dir="$art/zirgozar-$arch"
	if [ ! -d "$dir" ]; then echo "::error::artifact for architecture $arch is missing"; missing=$((missing + 1)); continue; fi
	ls "$dir"/zirgozar-*.apk  >/dev/null 2>&1 || { echo "::error::$arch: no zirgozar APK"; missing=$((missing + 1)); continue; }
	ls "$dir"/zirgozar_*_"$arch".ipk >/dev/null 2>&1 || { echo "::error::$arch: no zirgozar IPK for $arch"; missing=$((missing + 1)); continue; }
	for f in "$dir"/*.apk; do
		base=$(basename "$f" .apk)
		case "$base" in
			luci-app-*) cp -f "$f" "$rel/$base.apk" ;;      # noarch, one copy
			*)          cp -f "$f" "$rel/$base.$arch.apk" ;;
		esac
	done
	# .ipk filenames already carry the architecture
	for f in "$dir"/*.ipk; do cp -f "$f" "$rel/$(basename "$f")"; done
done
[ "$missing" -eq 0 ] || { echo "::error::$missing architecture(s) incomplete"; exit 1; }

cp build/keys/zirgozar.pem "$rel/zirgozar.pem"
python3 build/package-chunks.py "$rel" --index-only
printf 'unified-v1\n' > "$rel/PACKAGE_LAYOUT"
# The SBOM is written before SHA256SUMS so the manifest itself is covered by
# the checksum list the release verifies; it describes only the package
# assets, which keeps it out of any checksum cycle with SHA256SUMS.
bash build/make-sbom.sh "$rel"
( cd "$rel" && sha256sum -- * > SHA256SUMS && grep -v ' SHA256SUMS$' SHA256SUMS > /dev/null )

# integrity: every listed file verifies, and every asset is non-empty
( cd "$rel" && sha256sum -c --quiet SHA256SUMS )
for f in "$rel"/*; do [ -s "$f" ] || { echo "::error::empty release asset $f"; exit 1; }; done
napk=$(ls "$rel"/zirgozar-*.apk | wc -l); nipk=$(ls "$rel"/zirgozar_*.ipk | wc -l)
narch=$(printf '%s\n' $want_arches | wc -l)
[ "$napk" -ge "$narch" ] && [ "$nipk" -ge "$narch" ] || { echo "::error::expected >= $narch APK and IPK files, found $napk/$nipk"; exit 1; }
echo "release tree OK: $(ls "$rel" | wc -l) assets, $narch architectures, $napk APK / $nipk IPK, checksums verified"
