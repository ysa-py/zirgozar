#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-or-later
# Part of Zirgozar - https://github.com/dreamboxone/zirgozar
"""Write a deterministic SPDX 2.3 JSON SBOM for a directory of release files.

Usage: python3 build/make-sbom.py <assets-dir> <output-json>

The SBOM lists every file in the directory with its size and SHA-256. When
the repository has `zgz-brain/Cargo.toml`, the local adaptive engine is
recorded as a package with no external crate dependencies (std only).
"""

import datetime
import hashlib
import json
import os
import sys


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def rust_crate(root):
    cargo = os.path.join(root, "zgz-brain", "Cargo.toml")
    if not os.path.isfile(cargo):
        return None
    version = "0.0.0"
    deps_empty = True
    in_package = False
    in_deps = False
    with open(cargo, "r", encoding="utf-8") as f:
        for line in f:
            s = line.strip()
            if s.startswith("["):
                in_package = s == "[package]"
                # Any [dependencies] or [dependencies.NAME] table counts.
                in_deps = s == "[dependencies]" or s.startswith("[dependencies.")
                continue
            if not s or s.startswith("#"):
                continue
            if in_package and s.startswith("version") and "=" in s:
                version = s.split("=", 1)[1].strip().strip('"')
            elif in_deps:
                deps_empty = False
    return version, deps_empty


def main(argv):
    if len(argv) != 3:
        print(__doc__.strip(), file=sys.stderr)
        return 2
    assets, out = argv[1], argv[2]
    if not os.path.isdir(assets):
        print("make-sbom: assets directory not found: %s" % assets, file=sys.stderr)
        return 1
    out_abs = os.path.abspath(out)
    files = []
    for dirpath, dirnames, filenames in os.walk(assets):
        dirnames.sort()
        for name in sorted(filenames):
            full = os.path.join(dirpath, name)
            if os.path.abspath(full) == out_abs:
                continue
            rel = os.path.relpath(full, assets).replace(os.sep, "/")
            files.append((rel, full))
    files.sort()
    entries = []
    digest = hashlib.sha256()
    for rel, full in files:
        size = os.path.getsize(full)
        checksum = sha256_file(full)
        digest.update(("%s:%d:%s\n" % (rel, size, checksum)).encode())
        entries.append(
            {
                "fileName": rel,
                "SPDXID": "SPDXRef-File-" + hashlib.sha256(rel.encode()).hexdigest()[:16],
                "checksums": [{"algorithm": "SHA256", "checksumValue": checksum}],
                "licenseConcluded": "AGPL-3.0-or-later",
                "copyrightText": "NOASSERTION",
            }
        )
    epoch = os.environ.get("SOURCE_DATE_EPOCH")
    if epoch and epoch.isdigit():
        created = datetime.datetime.fromtimestamp(
            int(epoch), tz=datetime.timezone.utc
        ).strftime("%Y-%m-%dT%H:%M:%SZ")
    else:
        created = datetime.datetime.now(tz=datetime.timezone.utc).strftime(
            "%Y-%m-%dT%H:%M:%SZ"
        )
    packages = [
        {
            "name": "zirgozar-release",
            "SPDXID": "SPDXRef-Package-zirgozar-release",
            "versionInfo": "NOASSERTION",
            "downloadLocation": "NOASSERTION",
            "licenseConcluded": "AGPL-3.0-or-later",
            "licenseDeclared": "AGPL-3.0-or-later",
            "copyrightText": "NOASSERTION",
            "filesAnalyzed": bool(entries),
            "packageVerificationCode": {
                "packageVerificationCodeValue": digest.hexdigest()
            },
            "hasFiles": [e["SPDXID"] for e in entries],
        }
    ]
    crate = rust_crate(".")
    if crate is not None:
        version, deps_empty = crate
        packages.append(
            {
                "name": "zgz-brain",
                "SPDXID": "SPDXRef-Package-zgz-brain",
                "versionInfo": version,
                "downloadLocation": "NOASSERTION",
                "licenseConcluded": "AGPL-3.0-or-later",
                "licenseDeclared": "AGPL-3.0-or-later",
                "copyrightText": "NOASSERTION",
                "filesAnalyzed": False,
                "description": (
                    "Local adaptive network-strategy engine (Rust, static musl); "
                    + ("no external crates (std only)"
                       if deps_empty
                       else "external crates listed in zgz-brain/Cargo.lock")
                ),
            }
        )
    doc = {
        "spdxVersion": "SPDX-2.3",
        "dataLicense": "CC0-1.0",
        "SPDXID": "SPDXRef-DOCUMENT",
        "name": "zirgozar-release-sbom",
        "documentNamespace": "https://spdx.org/spdxdocs/zirgozar-release-" + digest.hexdigest(),
        "creationInfo": {
            "created": created,
            "creators": ["Tool: build/make-sbom.py"],
        },
        "packages": packages,
        "files": entries,
        "relationships": [
            {
                "spdxElementId": "SPDXRef-DOCUMENT",
                "relationshipType": "DESCRIBES",
                "relatedSpdxElement": "SPDXRef-Package-zirgozar-release",
            }
        ],
    }
    parent = os.path.dirname(out_abs)
    if parent:
        os.makedirs(parent, exist_ok=True)
    with open(out, "w", encoding="utf-8") as f:
        json.dump(doc, f, indent=2, sort_keys=True)
        f.write("\n")
    print("sbom: wrote %s (%d files, %d packages)" % (out, len(entries), len(packages)))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
