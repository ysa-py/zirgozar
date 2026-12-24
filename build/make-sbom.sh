#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 dreamboxone <https://t.me/routekernel1>
# Part of Zirgozar - https://github.com/dreamboxone/zirgozar
#
# Emit an SPDX 2.3 SBOM for a directory of release assets: every .apk and
# .ipk with its SHA-256 and size, plus the source revision that produced
# them. The document is reproducible - file order is sorted, keys are
# sorted, and the creation timestamp is the source commit's date - so the
# same tree always yields the same bytes. Writes <dir>/sbom.spdx.json.
set -euo pipefail
dir="${1:?usage: make-sbom.sh <artifacts-dir>}"
[ -d "$dir" ] || { echo "::error::not a directory: $dir" >&2; exit 1; }
revision="$(git rev-parse HEAD 2>/dev/null || echo unknown)"
created="$(git log -1 --format=%cI 2>/dev/null || date -u +%Y-%m-%dT%H:%M:%SZ)"
python3 - "$dir" "$revision" "$created" <<'PY'
import hashlib
import json
import os
import sys

directory, revision, created = sys.argv[1:4]
files = []
for name in sorted(os.listdir(directory)):
    if not (name.endswith(".apk") or name.endswith(".ipk")):
        continue
    path = os.path.join(directory, name)
    if not os.path.isfile(path):
        continue
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    files.append((name, digest.hexdigest(), os.path.getsize(path)))
if not files:
    print("::error::no .apk or .ipk assets to describe", file=sys.stderr)
    sys.exit(1)
document = {
    "spdxVersion": "SPDX-2.3",
    "dataLicense": "CC0-1.0",
    "SPDXID": "SPDXRef-DOCUMENT",
    "name": "zirgozar-release",
    "documentNamespace": "https://github.com/ysa-py/zirgozar/spdx/zirgozar-release",
    "creationInfo": {"created": created, "creators": ["Tool: zirgozar-make-sbom"]},
    "comment": "source revision %s" % revision,
    "files": [
        {
            "SPDXID": "SPDXRef-%04d" % index,
            "fileName": name,
            "checksums": [{"algorithm": "SHA256", "checksumValue": sha256}],
            "fileComment": "size=%d" % size,
        }
        for index, (name, sha256, size) in enumerate(files, 1)
    ],
}
with open(os.path.join(directory, "sbom.spdx.json"), "w", encoding="utf-8") as out:
    json.dump(document, out, indent=2, sort_keys=True)
    out.write("\n")
print("sbom: %d assets described" % len(files))
PY
