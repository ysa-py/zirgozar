#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
#
# One-time setup of the APK release signing key (the ZGZ_RELEASE_APK_KEY
# repository secret).
#
# A release is signed with a private key; the matching public key is committed
# as build/keys/zirgozar.pem and the release build refuses to run unless the
# two belong together. A fork cannot sign with the upstream author's private
# key, so a fork that wants to publish its own releases must create its own
# key pair ONCE. This script does exactly that and nothing else:
#
#   sh tools/make-release-key.sh [OUTDIR]
#
# * generates an RSA-4096 private key in OUTDIR (default: ./zirgozar-release-key,
#   mode 0600),
# * writes the matching public key to build/keys/zirgozar.pem,
# * prints the exact command that stores the private key as the repository
#   secret. It never talks to GitHub and never prints the private key.
#
# It refuses to replace an existing public key unless it is told that you
# understand this changes the trust anchor of every package users have
# already installed:   ZGZ_REPLACE_TRUST_ANCHOR=yes sh tools/make-release-key.sh
set -eu

cd "$(dirname "$0")/.."
out="${1:-zirgozar-release-key}"
pub="${ZGZ_PUBLIC_KEY_PATH:-build/keys/zirgozar.pem}"
priv="$out/zirgozar-release.key"

command -v openssl >/dev/null 2>&1 || { echo "error: openssl is required" >&2; exit 1; }

if [ -e "$priv" ]; then
	echo "error: $priv already exists; refusing to overwrite a private key" >&2
	exit 1
fi
if [ -s "$pub" ] && [ "${ZGZ_REPLACE_TRUST_ANCHOR:-}" != yes ]; then
	cat >&2 <<EOF
error: $pub already holds a public key.
Replacing it changes the signing trust anchor: packages signed with the new key
can only be installed by users who add the new public key, and the previous
key can no longer be used for releases from this repository.
If that is what you want, re-run with ZGZ_REPLACE_TRUST_ANCHOR=yes.
EOF
	exit 1
fi

umask 077
mkdir -p "$out"
openssl genpkey -quiet -algorithm RSA -pkeyopt rsa_keygen_bits:4096 -out "$priv"
chmod 600 "$priv"
umask 022
mkdir -p "$(dirname "$pub")"
openssl pkey -in "$priv" -pubout -out "$pub"

# self-check: the pair must match before anything is stored anywhere
tmp="$(mktemp)"; trap 'rm -f "$tmp"' EXIT
openssl pkey -in "$priv" -pubout -out "$tmp"
cmp -s "$tmp" "$pub" || { echo "error: generated key pair does not match" >&2; exit 1; }

cat <<EOF
Created:
  private key  $priv      (keep it secret, back it up, never commit it)
  public key   $pub   (commit this file)

Next, once:
  gh secret set ZGZ_RELEASE_APK_KEY --repo <owner>/<repo> < "$priv"
  git add $pub && git commit -m "Release signing: publish the fork's public key"

Then delete $priv from this machine once it is backed up somewhere safe.
After that, "Run workflow" with publish_release=true can sign and publish.
EOF
