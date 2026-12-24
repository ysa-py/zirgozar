#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-or-later
"""Generate a deterministic baseline inventory from tracked source only."""
import argparse
import hashlib
import json
import re
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def git(*args):
    return subprocess.check_output(["git", *args], cwd=ROOT, text=True).strip()


def read(path, ref=None):
    if ref:
        return subprocess.check_output(["git", "show", f"{ref}:{path}"], cwd=ROOT)
    return (ROOT / path).read_bytes()


def lines(path, ref=None):
    return read(path, ref).decode("utf-8", errors="replace").splitlines()


def match(path, pattern, ref=None):
    return [m.group(1) for line in lines(path, ref) if (m := re.search(pattern, line))]


def unique(items):
    return sorted(set(items))


BUNDLE_ROOT = "contrib/github-tunnel-proxy/"


def relocated_baseline_path(path):
    """
    Older inventory entries used repository-root paths. The tunnel sources now
    live in contrib/ so they remain reviewable without being installed as a
    repository-root application or mistaken for an active GitHub-hosted tunnel.
    The encrypted sessions/ payload is ephemeral runtime state, not source.
    """
    if path == "package.json":
        return BUNDLE_ROOT + "package.json"
    if path.startswith(("agent/", "rotate/")):
        return BUNDLE_ROOT + path
    if path.startswith("test/") and path.endswith(".test.mjs"):
        return BUNDLE_ROOT + path
    return None


def baseline_path_present(path, current_paths):
    if path in current_paths:
        return True
    if path.startswith("sessions/"):
        # Ephemeral encrypted session payloads are intentionally excluded from
        # source control, so their absence is not a source/interface deletion.
        return True
    relocated = relocated_baseline_path(path)
    return bool(relocated and relocated in current_paths)


def generate(ref=None):
    files = (git("ls-tree", "-r", "--name-only", "-z", ref) if ref else git("ls-files", "-z")).split("\0")
    files = [p for p in files if p]
    modes = {}
    for entry in (git("ls-tree", "-r", ref) if ref else git("ls-files", "--stage")).splitlines():
        metadata, path = entry.split("\t", 1)
        modes[path] = metadata.split()[0]
    manifest = {}
    for path in files:
        raw = read(path, ref)
        manifest[path] = {"sha256": hashlib.sha256(raw).hexdigest(), "bytes": len(raw), "mode": modes.get(path, "")}
    backend = "package/zirgozar/files/luci.zirgozar"
    clients = "package/zirgozar/files/luci.zirgozar_clients"
    config = "package/zirgozar/files/zirgozar.config"
    rotation = "contrib/github-tunnel-proxy/rotate/zirgozar_gt_rotate.config"
    ui = "package/luci-app-zirgozar/root/www/luci-static/resources/view/zirgozar"
    menu = "package/luci-app-zirgozar/root/usr/share/luci/menu.d/luci-app-zirgozar.json"
    def uci_sections(path):
        names = []
        for line in lines(path, ref):
            m = re.match(r"^config\s+[A-Za-z0-9_]+\s+(?:[\'\"]([A-Za-z0-9_-]+)[\'\"]|([A-Za-z0-9_-]+))", line)
            if m:
                names.append(m.group(1) or m.group(2))
        return names
    def rpc_methods(path):
        text = read(path, ref).decode("utf-8", errors="replace")
        section = re.search(r'(?ms)^\s*list\)\s*\n(.*?)^\s*call\)', text)
        return re.findall(r'^\s{2}json_add_object "([A-Za-z0-9_]+)"', section.group(1), re.MULTILINE) if section else []
    return {
        "schema": 1,
        "baseline_commit": ref or git("rev-parse", "HEAD"),
        "tracked_files": len(files),
        "files": manifest,
        "interfaces": {
            "rpc": unique(rpc_methods(backend) + rpc_methods(clients)),
            "rpc_handlers": unique(match(backend, r'^method_([A-Za-z0-9_]+)\(\)', ref) + match(clients, r'^method_([A-Za-z0-9_]+)\(\)', ref)),
            "uci_sections": unique(uci_sections(config)),
            "uci_options": unique(match(config, r'^\s*option\s+([A-Za-z0-9_]+)', ref)),
            "rotation_uci_options": unique(match(rotation, r'^\s*option\s+([A-Za-z0-9_]+)', ref)),
            "luci_views": sorted(p for p in files if p.startswith(ui + "/") and p.endswith(".js")),
            "luci_routes": sorted(json.loads(read(menu, ref)).keys()),
            "package_executables": sorted(p for p in files if p.startswith("package/zirgozar/files/zgz-")),
            "tunnel_scripts": sorted(
                p
                for p in files
                if p.startswith("contrib/github-tunnel-proxy/")
                and p.endswith((".sh", ".mjs"))
            ),
            "workflows": sorted(p for p in files if p.startswith(".github/workflows/") and p.endswith(".yml")),
        },
    }


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--write", action="store_true")
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    target = ROOT / "compat/feature-inventory.json"
    generated = generate(None)
    if args.write:
        target.write_text(json.dumps(generated, indent=2, ensure_ascii=False) + "\n")
    if args.check:
        if not target.exists():
            raise SystemExit("compat/feature-inventory.json is missing")
        baseline = json.loads(target.read_text())
        current_paths = set(generated["files"])
        missing = sorted(
            path for path in baseline["files"]
            if not baseline_path_present(path, current_paths)
        )
        for key, old in baseline["interfaces"].items():
            if not isinstance(old, list):
                continue
            current = set(generated["interfaces"].get(key, []))
            for item in old:
                if item in current:
                    continue
                if key == "tunnel_scripts" and baseline_path_present(item, current_paths):
                    continue
                missing.append(key + ":" + item)
        excluded_sessions = sorted(
            path for path in baseline["files"]
            if path.startswith("sessions/") and path not in current_paths
        )
        if missing:
            raise SystemExit("compatibility loss: " + ", ".join(missing))
        relocated_count = sum(
            1 for path in baseline["files"]
            if path not in current_paths and relocated_baseline_path(path) in current_paths
        )
        print(
            f"compatibility: {len(baseline['files'])} baseline files/interfaces preserved; "
            f"{relocated_count} source paths recognized at contrib/; "
            f"{len(excluded_sessions)} encrypted runtime session artifact(s) intentionally not committed"
        )
    if not (args.write or args.check):
        print(json.dumps({k: (len(v) if isinstance(v, (list, dict)) else v) for k, v in generated.items()}, indent=2))


if __name__ == "__main__":
    main()
