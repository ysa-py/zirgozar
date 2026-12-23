# Owner setup — reproducing this work

Reviewed: 2026-12-23. Everything below is what was actually used to produce the
results in `TEST-REPORT.md`. Nothing here is a claim about a router.

## 1. Clone and branch

```sh
git clone https://github.com/ysa-py/zirgozar.git && cd zirgozar
git checkout arena/65187c9a-zirgozar          # PR #41
git rev-parse HEAD                             # the head you are on; it moves
                                               # with every push. 41964cd… was
                                               # the audited snapshot, not this
                                               # document's head
```

Never force-push, never merge, never switch to another branch for this work.

## 2. Host tooling

| Tool | Why | Notes |
|---|---|---|
| `shellcheck` | `build/check-shell-warnings.py`, `test-warning-policy.py` | install the `shellcheck` binary **or** the `.venv` copy; pass the absolute path |
| `node` ≥ 20 | half the suite is `test/*.js` | `node --check` over every `.js`/`.mjs` |
| `python3` | the other half | `py_compile` over every `.py` |
| `ruff` | `test/test-language-warnings.py` | pin the version the repo pins; pass the **absolute** path |
| `ucode` | `zgz-sbconfig`, `check-native-languages.py`, part of `test-aether.sh` | build from `ucode-lang/ucode` (the `openwrt/ucode` API path 404s) against `json-c`; needs `pkg-config`, which this host lacks — a python3 shim at `/tmp/shim/pkg-config` was used |
| `ucode` on `PATH` | `test-aether.sh` runs 71/0 with it, 0/0 without | **never** set `RIG_UCODE_MODULE_DIR` unless the `digest` module is really built — it makes the full run exit non-zero with 0 failures |

```sh
export PATH="/path/to/ucode-prefix/bin:$PWD/.venv/bin:$PATH"
export LD_LIBRARY_PATH="/path/to/ucode-prefix/lib:/path/to/jsonc-prefix/lib"
```

## 3. Real Xray cores (required for anything claiming real-core evidence)

Build from the tag, never from a random binary — the version string must be
traceable to a commit:

```sh
git clone -q --depth 1 --branch <tag> https://github.com/XTLS/Xray-core <dir>
# append a `replace ( … )` block mapping every non-GitHub module to local copies
export PATH=$PWD/.venv/bin:$PATH GOPROXY=direct GOSUMDB=off GOFLAGS=-mod=mod GOPRIVATE='*'
timeout 1500 go build -o <out> ./main      # target is ./main, not .
```

Used in this session:

| Binary | Tag | Commit |
|---|---|---|
| `/tmp/xbuild/xray122` | `v26.12.22` | `cb0b20ee851d7fd68a903756b0c6ae3cd6486349` |
| `/tmp/xbuild/xray119` | `v26.11.9` | `676eaf66f8f05d4d558ee7a74b4736623d3feeb9` |
| `/tmp/xbuild/patterniha` | `v26.11.20` (patterniha/Xray-core) | `6027c915b0067cf98ae1eeb9ca67356dbcb742ad` |

`proxy.golang.org` is unreachable from this sandbox: `GOPROXY=direct` plus a
local `replace` block is mandatory. `WireGuard/wireguard-go` (not `wireguard`),
`googleapis/go-genproto` (not `genproto`), `go-yaml/yaml` tag `v2.4.0` for
`gopkg.in/yaml.v2`, and a synthesised `go.yaml.in/yaml/v3` are the usual traps.

## 4. Running the suites

```sh
RIG_XRAY=/path/to/xray sh test/run.sh                 # everything
RIG_XRAY=/path/to/xray sh test/test-block-enforcement.sh
RIG_XRAY=/path/to/xray RIG_DNSMASQ=/usr/sbin/dnsmasq sh test/test-profile-dnsgate.sh
```

Use a separate `RIG_ROOT` per suite when running several in one shell, and kill
background suites **by PID** — `pkill -f "test/run.sh"` matches the invoking
command line and kills your own shell.

Gates, in this order:

```sh
sh -n <every shell file>
shellcheck --norc --severity=error --shell=sh <every shell file>
python3 test/test-warning-policy.py
python3 build/check-shell-warnings.py <base-sha> /tmp/out.json
node --check <every .js/.mjs> && python3 -m py_compile <every .py>
```

`check-shell-warnings.py` needs a positional base **and** output path;
`check-language-warnings.py` needs four arguments and a commit that exists in
history — if it does not, let CI run it.

## 5. Pushing

```sh
git push origin arena/65187c9a-zirgozar     # normal push only
gh pr checks 41
```

No force-push, no merge, no closing either PR.

## 6. What this host cannot do

| Thing | Status |
|---|---|
| `sh build/build-apk.sh` | **BLOCKED** — OpenWrt SDK host unreachable |
| Physical AC-1304 | **HARDWARE-PENDING** |
| Real Aether 2.4.0 | **BLOCKED** — release asset host unreachable |
| `test-balancing-live.sh` | fails here: `http://www.gstatic.com/generate_204` unreachable (pre-existing, not in CI) |
| `proxy.golang.org`, `dl.google.com`, `deb.debian.org`, `release-assets.githubusercontent.com` | unreachable by sandbox policy |
