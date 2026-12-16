#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-or-later
"""Fail closed if an inventoried Zirgozar interface/default disappears.

The checked-in baseline is extracted from the pre-change commit named in
compat/feature-inventory.json. New interfaces are allowed. Removing/renaming
an inventoried package file, CLI helper, LuCI view/menu path, UCI option or
RPC method, or changing a recorded UCI default requires an explicit update to
the compatibility design and its regression tests.
"""
from __future__ import annotations

import json
import re
import sys
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[1]
MANIFEST = ROOT / "compat" / "feature-inventory.json"


def parse_uci(path: Path) -> tuple[list[dict[str, str]], list[dict[str, str]]]:
    sections: list[dict[str, str]] = []
    entries: list[dict[str, str]] = []
    current = {"type": "", "name": ""}
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        match = re.fullmatch(r"config\s+(\S+)(?:\s+(['\"])(.*?)\2)?\s*", line)
        if match:
            current = {"type": match.group(1), "name": match.group(3) or ""}
            sections.append(current.copy())
            continue
        match = re.fullmatch(r"(option|list)\s+(\S+)\s+(['\"])(.*)\3\s*", line)
        if match:
            entries.append(
                {
                    "section_type": current["type"],
                    "section_name": current["name"],
                    "kind": match.group(1),
                    "key": match.group(2),
                    "default": match.group(4),
                }
            )
    return sections, entries


def key(entry: dict[str, str]) -> tuple[str, str, str, str]:
    return (
        entry["section_type"],
        entry["section_name"],
        entry["kind"],
        entry["key"],
    )


def current_rpc(path: Path) -> dict[str, set[str]]:
    document = json.loads(path.read_text(encoding="utf-8"))
    result: dict[str, set[str]] = {}
    for role, rules in document.get("luci-app-zirgozar", {}).items():
        if role not in {"read", "write"}:
            continue
        for object_name, methods in rules.get("ubus", {}).items():
            result[f"{role}:{object_name}"] = set(methods)
    return result


def main() -> int:
    baseline = json.loads(MANIFEST.read_text(encoding="utf-8"))
    failures: list[str] = []
    config = ROOT / "package/zirgozar/files/zirgozar.config"
    sections, entries = parse_uci(config)
    current_entries = {key(item): item["default"] for item in entries}
    for item in baseline["uci"]["entries"]:
        identity = key(item)
        if identity not in current_entries:
            failures.append("missing UCI entry: " + ".".join(identity))
        elif current_entries[identity] != item["default"]:
            failures.append(
                "changed UCI default: "
                + ".".join(identity)
                + f" (baseline={item['default']!r}, current={current_entries[identity]!r})"
            )

    # Keep every package path in the baseline; this catches lost init scripts,
    # assets, translations and helper files in addition to named interfaces.
    for relpath in baseline.get("package_files", []):
        if not (ROOT / relpath).exists():
            failures.append(f"missing baseline package file: {relpath}")

    current_exec = {
        p.name for p in (ROOT / "package/zirgozar/files").glob("zgz-*") if p.is_file()
    }
    for name in baseline["executables"]:
        if name not in current_exec:
            failures.append(f"missing CLI/helper: {name}")

    current_views = {
        str(p.relative_to(ROOT))
        for p in (ROOT / "package/luci-app-zirgozar/root/www/luci-static/resources/view/zirgozar").rglob("*.js")
    }
    for relpath in baseline["luci_views"]:
        if relpath not in current_views:
            failures.append(f"missing LuCI view: {relpath}")

    menu_path = ROOT / "package/luci-app-zirgozar/root/usr/share/luci/menu.d/luci-app-zirgozar.json"
    menu = json.loads(menu_path.read_text(encoding="utf-8"))
    for route in baseline["luci_menu_paths"]:
        if route not in menu:
            failures.append(f"missing LuCI menu route: {route}")

    init_dir = ROOT / "package/zirgozar/files"
    current_init = {
        p.name for p in init_dir.iterdir() if p.is_file() and (p.name.endswith(".init") or p.name.endswith(".hotplug"))
    }
    for name in baseline["init_and_hotplug_scripts"]:
        if name not in current_init:
            failures.append(f"missing init/hotplug script: {name}")

    acl_path = ROOT / "package/luci-app-zirgozar/root/usr/share/rpcd/acl.d/luci-app-zirgozar.json"
    rpc = current_rpc(acl_path)
    for object_role, methods in baseline["rpc_acl_methods"].items():
        absent = set(methods) - rpc.get(object_role, set())
        for method in sorted(absent):
            failures.append(f"missing RPC ACL method: {object_role}:{method}")

    parser = (ROOT / "package/zirgozar/files/zgz-parse").read_text(encoding="utf-8")
    for scheme in baseline["protocol_uri_schemes"]:
        if scheme not in parser:
            failures.append(f"missing parser URI scheme: {scheme}")

    if failures:
        print("COMPAT INVENTORY FAIL")
        for failure in failures:
            print(" - " + failure)
        return 1

    additions = len(entries) - len(baseline["uci"]["entries"])
    print(
        "COMPAT INVENTORY OK: "
        f"{len(baseline['package_files'])} baseline package paths, "
        f"{len(baseline['executables'])} helpers, "
        f"{len(baseline['luci_views'])} LuCI views, "
        f"{sum(len(v) for v in baseline['rpc_acl_methods'].values())} RPC ACL entries, "
        f"{len(baseline['uci']['entries'])} UCI defaults preserved; "
        f"{additions} additional UCI entries."
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
