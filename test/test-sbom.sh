#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 dreamboxone <https://t.me/routekernel1>
# Part of Zirgozar - https://github.com/dreamboxone/zirgozar
#
# The SBOM manifest: correct SPDX document, every package asset hashed and
# nothing else listed, reproducible bytes across runs, and honest failures
# on inputs it cannot describe.
. "$(dirname "$0")/rig.sh"
rig_setup
command -v python3 >/dev/null 2>&1 || { echo '  skip - the SBOM test needs python3'; rig_report; exit $?; }

FIX="$RIG/sbom-fixture"
rm -rf "$FIX"; mkdir -p "$FIX"
printf 'apk-one\n' > "$FIX/zirgozar_1.0_x86_64.apk"
printf 'apk-two-content\n' > "$FIX/zirgozar_1.0_mips_24kc.apk"
printf 'ipk-one\n' > "$FIX/zirgozar_1.0_x86_64.ipk"
printf 'not a package\n' > "$FIX/README.txt"
printf 'deadbeef  README.txt\n' > "$FIX/SHA256SUMS"

if bash "$RIG_SRC/build/make-sbom.sh" "$FIX" > "$RIG/sbom.out" 2>&1; then
	ok 'the SBOM generator runs and exits 0'
else
	bad "the SBOM generator failed: $(cat "$RIG/sbom.out")"
fi

if python3 - "$FIX" <<'PY'
import hashlib, json, os, sys
directory = sys.argv[1]
with open(os.path.join(directory, "sbom.spdx.json")) as handle:
    doc = json.load(handle)
assert doc["spdxVersion"] == "SPDX-2.3", doc["spdxVersion"]
assert doc["SPDXID"] == "SPDXRef-DOCUMENT"
assert doc["name"] == "zirgozar-release"
assert doc["documentNamespace"].startswith("https://")
assert "created" in doc["creationInfo"] and doc["creationInfo"]["creators"]
names = {entry["fileName"] for entry in doc["files"]}
assert names == {
    "zirgozar_1.0_x86_64.apk",
    "zirgozar_1.0_mips_24kc.apk",
    "zirgozar_1.0_x86_64.ipk",
}, names
for entry in doc["files"]:
    path = os.path.join(directory, entry["fileName"])
    digest = hashlib.sha256(open(path, "rb").read()).hexdigest()
    assert entry["checksums"] == [{"algorithm": "SHA256", "checksumValue": digest}], entry
    assert entry["fileComment"].startswith("size=")
PY
then ok 'the document is SPDX 2.3 and every listed hash matches the file'
else bad 'the SBOM document is malformed or its hashes are wrong'
fi

if grep -q 'README.txt\|SHA256SUMS' "$FIX/sbom.spdx.json"; then
	bad 'a non-package file leaked into the SBOM'
else
	ok 'only package assets are described'
fi

if grep -q "source revision $(git rev-parse HEAD)" "$FIX/sbom.spdx.json"; then
	ok 'the document names the source revision that produced the tree'
else
	bad 'the source revision is missing from the SBOM'
fi

cp "$FIX/sbom.spdx.json" "$RIG/sbom.first"
bash "$RIG_SRC/build/make-sbom.sh" "$FIX" >/dev/null 2>&1
if cmp -s "$RIG/sbom.first" "$FIX/sbom.spdx.json"; then
	ok 'the same tree yields byte-identical SBOMs (reproducible)'
else
	bad 'two runs over the same tree produced different SBOM bytes'
fi

EMPTY="$RIG/sbom-empty"; rm -rf "$EMPTY"; mkdir -p "$EMPTY"
if bash "$RIG_SRC/build/make-sbom.sh" "$EMPTY" >/dev/null 2>&1; then
	bad 'an empty asset directory must fail, not describe nothing'
else
	ok 'an empty asset directory fails instead of emitting an empty SBOM'
fi

if bash "$RIG_SRC/build/make-sbom.sh" "$RIG/does-not-exist" >/dev/null 2>&1; then
	bad 'a missing directory must fail'
else
	ok 'a missing directory fails'
fi

rig_report
