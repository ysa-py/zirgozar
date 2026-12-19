#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# Idempotent, non-destructive user-local development bootstrap for Zirgozar.
# It never uses root, never edits shell profiles and never installs to the
# user's router. Optional tools are installed only after a published SHA-256
# digest is verified. Existing tools are left untouched.
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TOOLS="${ZGZ_TOOLS_DIR:-$ROOT/.test-tools}"
DRY="${ZGZ_BOOTSTRAP_DRY_RUN:-0}"
mkdir -p "$TOOLS"

say() { printf '%s\n' "$*"; }
have() { command -v "$1" >/dev/null 2>&1; }
version_of() {
	case "$(basename "$1")" in
		sh) printf 'POSIX sh\n' ;;
		openssl) "$1" version 2>&1 | head -1 ;;
		actionlint) "$1" -version 2>&1 | head -1 ;;
		*) "$1" --version 2>&1 | head -1 ;;
	esac
}

say "== Zirgozar development bootstrap =="
say "root: $ROOT"
say "user-local tools: $TOOLS (dry-run=$DRY)"
say "host: $(uname -srm)  user: $(id -un 2>/dev/null || echo unknown)"

# --- required basics ---------------------------------------------------------
missing=0
for tool in sh git curl jq openssl python3 make node npm; do
	if have "$tool"; then
		say "ok   $tool: $(version_of "$tool")"
	else
		say "MISS $tool (install it with the system package manager; no root escalation is attempted)"
		missing=1
	fi
done

node_major="$(node -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0)"
[ "$node_major" -ge 22 ] || { say "FAIL node >= 22 is required by contrib/github-tunnel-proxy"; missing=1; }

# --- Rust Brain --------------------------------------------------------------
if [ -x "${CARGO_HOME:-$HOME/.cargo}/bin/cargo" ]; then
	PATH="${CARGO_HOME:-$HOME/.cargo}/bin:$PATH"
fi
if have cargo; then
	say "ok   cargo: $(cargo --version)"
	say "ok   rustc: $(rustc --version)"
	(cd "$ROOT/zgz-brain" && cargo fmt --all -- --check >/dev/null 2>&1) \
		&& say "ok   rustfmt available" || say "MISS rustfmt (rustup component add rustfmt)"
	(cd "$ROOT/zgz-brain" && cargo clippy --version >/dev/null 2>&1) \
		&& say "ok   clippy available" || say "MISS clippy (rustup component add clippy)"
	have rustup && rustup target list --installed 2>/dev/null | grep -q 'x86_64-unknown-linux-musl' \
		&& say "ok   rust target x86_64-unknown-linux-musl" \
		|| say "note x86_64-unknown-linux-musl target not installed (rustup target add x86_64-unknown-linux-musl)"
else
	say "MISS cargo/rustc: install Rust from the official rustup release, pinned by your CI policy"
	missing=1
fi

# --- Go provisioning engine --------------------------------------------------
GO="$TOOLS/go/bin/go"
if [ -x "$GO" ]; then
	say "ok   go (local): $("$GO" version)"
elif have go; then
	say "ok   go: $(go version)"
else
	say "note Go 1.22.10 is needed for tools/gtcrypto; fetching official tarball to $TOOLS/go"
	if [ "$DRY" = 1 ]; then
		say "dry-run: skipped Go download"
	else
		meta="$(curl -fsSL --max-time 30 'https://go.dev/dl/?mode=json')" || {
			say "FAIL could not read official Go release metadata"; missing=1; meta=""
		}
		if [ -n "$meta" ]; then
			python3 - "$meta" "$TOOLS" <<'PY'
import json, os, sys, urllib.request, hashlib, tarfile
meta = json.loads(sys.argv[1]); dest = sys.argv[2]
files = next(r for r in meta if r.get("version") == "go1.22.10")["files"]
item = next(f for f in files if f.get("os") == "linux" and f.get("arch") == "amd64" and f.get("kind") == "archive")
url = "https://go.dev/dl/" + item["filename"]
archive = os.path.join(dest, item["filename"])
print("downloading", url)
urllib.request.urlretrieve(url, archive)
digest = hashlib.sha256(open(archive, "rb").read()).hexdigest()
if digest != item["sha256"]:
    os.unlink(archive)
    raise SystemExit("Go archive SHA-256 mismatch")
with tarfile.open(archive) as tf:
    tf.extractall(dest)
print("verified", digest, "installed", os.path.join(dest, "go", "bin", "go"))
PY
			missing=$((missing + 0))
		fi
	fi
fi
if [ ! -x "$GO" ] && [ "$DRY" != 1 ] && [ -x "$TOOLS/go/bin/go" ]; then
	say "ok   go (local): $("$TOOLS/go/bin/go" version)"
fi

# --- verified optional verification tools -----------------------------------
fetch_release() { # name repo tag asset binary-name
	name="$1" repo="$2" tag="$3" asset="$4" bin="$5"
	if [ -x "$TOOLS/$name/$bin" ]; then
		say "ok   $name: $(version_of "$TOOLS/$name/$bin")"
		return 0
	fi
	if [ "$DRY" = 1 ]; then
		say "dry-run: would fetch $name $tag ($asset)"
		return 0
	fi
	curl -fsSL --max-time 30 "https://api.github.com/repos/$repo/releases/tags/$tag" > "$TOOLS/$name.release.json" || {
		say "FAIL $name release metadata unavailable"; return 1
	}
	python3 - "$TOOLS/$name.release.json" "$asset" "$TOOLS/$name" <<'PY' || return 1
import json, os, sys, urllib.request, hashlib, tarfile
meta = json.load(open(sys.argv[1])); asset = sys.argv[2]; out = sys.argv[3]
item = next(a for a in meta["assets"] if a["name"] == asset)
digest = item.get("digest") or ""
if not digest.startswith("sha256:"):
    raise SystemExit("published asset sha256 digest missing; refusing unverified download")
path = os.path.join(os.path.dirname(out), asset)
urllib.request.urlretrieve(item["browser_download_url"], path)
actual = hashlib.sha256(open(path, "rb").read()).hexdigest()
if actual != digest.split(":", 1)[1]:
    os.unlink(path)
    raise SystemExit("asset SHA-256 mismatch")
os.makedirs(out, exist_ok=True)
with tarfile.open(path) as tf:
    tf.extractall(out)
print("verified", actual, "installed", out)
PY
	[ -x "$TOOLS/$name/$bin" ] && say "ok   $name: $(version_of "$TOOLS/$name/$bin")" || say "FAIL $name binary missing"
}
fetch_release actionlint rhysd/actionlint v1.7.12 actionlint_1.7.12_linux_amd64.tar.gz actionlint || true
fetch_release gitleaks gitleaks/gitleaks v8.30.1 gitleaks_8.30.1_linux_x64.tar.gz gitleaks || true

say ""
if [ "$missing" = 0 ]; then
	say "bootstrap complete: core prerequisites are present (no system files changed)"
else
	say "bootstrap complete with missing core prerequisites listed above"
fi
say "export PATH=\"$TOOLS/go/bin:\$HOME/.cargo/bin:\$PATH\""
