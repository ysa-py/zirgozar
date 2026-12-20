#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Decompress a checksum-verified official OpenWrt image for the System-QEMU test.
# GNU gzip returns 2 for a complete stream followed by trailing non-gzip bytes.
# This is accepted only for that exact diagnostic, after the caller has checked
# the published SHA-256, and only when qemu-img can inspect the resulting image.

qemu_decompress_verified_image() {
	archive=$1
	disk=$2
	qemu_img=$3
	summary=$4
	diagnostic=$5

	if gzip -dc "$archive" > "$disk" 2> "$diagnostic"; then
		:
	else
		gzip_rc=$?
		if [ "$gzip_rc" -ne 2 ] || ! grep -Fq 'decompression OK, trailing garbage ignored' "$diagnostic"; then
			cat "$diagnostic" >&2
			echo "gzip failed to decompress the OpenWrt image (exit $gzip_rc)" >&2
			return 1
		fi
		printf 'INFO  ignored trailing bytes after the complete gzip stream; official SHA-256 was verified and qemu-img validation follows\n' >> "$summary"
	fi

	[ -s "$disk" ] || {
		echo "decompressed OpenWrt image is empty" >&2
		return 1
	}
	"$qemu_img" info -f raw "$disk" >/dev/null 2>&1 || {
		echo "qemu-img could not inspect the decompressed OpenWrt raw image" >&2
		return 1
	}
}
