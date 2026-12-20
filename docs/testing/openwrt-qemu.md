# Real OpenWrt guest integration tests

The `OpenWrt QEMU install and LuCI integration` workflow boots the official
x86/64 kernel and ext4 root filesystem for two supported release families:

| OpenWrt image | Package format under test |
|---|---|
| 24.10.8 | IPK / opkg |
| 25.12.6 | APK / apk |

The downloaded kernel and root filesystem are checked against release-specific
SHA-256 values before QEMU starts. The guest is a real OpenWrt system; the
workflow does not substitute Ubuntu, Docker, shell mocks, or an SDK chroot for
the router runtime.

## What the guest test verifies

1. The official OpenWrt kernel boots the matching ext4 root filesystem and
   exposes its release identity on the serial console.
2. The harness configures the second QEMU user-mode NIC (`eth1`) with the
   deterministic SLIRP guest address (`10.0.2.15/24`), gateway (`10.0.2.2`),
   and DNS forwarder (`10.0.2.3`). It verifies the default route, performs a
   real DNS lookup inside the guest, and tests HTTPS feed access through a
   temporary host-side relay restricted to `downloads.openwrt.org:443`.
   Clients using CONNECT get a byte-for-byte TLS tunnel; older BusyBox
   downloaders using absolute-form GET are relayed through certificate-verified
   HTTPS on the runner. The relay rejects other hosts and ports. The guest's
   native `apk` and `opkg` clients still update feeds and install the real
   packages inside OpenWrt, so signature checks, dependency resolution, and
   LuCI runtime tests are not mocked.
3. The built `zirgozar` and `luci-app-zirgozar` packages are copied into the
   guest under their original filenames and installed with the release's native
   package manager. APK archives are passed as relative `./*.apk` file
   constraints so apk-tools recognizes them as local archives.
4. The main init script, GT crypto executable, LuCI RPC backend, default UCI
   files, LuCI view, menu entry, and RPC ACL are present after installation.
5. The server configuration remains mode `0600` after package construction
   and installation.
6. The S94 dependency service runs after package installation and replaces
   stock `dnsmasq` with `dnsmasq-full`; the test checks the installed provider.
7. rpcd and uhttpd start; the `luci.zirgozar` ubus object is registered and
   its real `health` method returns the installed package version; the LuCI
   dispatcher responds and the GitHub Tunnel JavaScript view is served over
   HTTP.

The CI APK is signed with a disposable per-run RSA key. The public half is
installed into the guest's APK trust directory. The private key is deleted
after the package build and is not a release-signing key.

## Isolation and permissions

The job runs on a disposable GitHub-hosted Ubuntu runner and starts QEMU with
TCG user-mode networking. The workflow token has `contents: read` only;
checkout does not persist credentials. It does not request repository write,
Actions write, pull-request write, deployment, or secret permissions. It
does not use a self-hosted runner, router login, production credentials,
real VPN profile, or live tunnel. Guest-to-host access is limited to a short-lived HTTP server that serves the
two packages and, for APK, the temporary public signing key, plus a short-lived HTTPS relay restricted to `downloads.openwrt.org:443`.
It supports CONNECT tunnelling and the absolute-form GET used by some BusyBox
downloaders. Both listeners are shut down when the QEMU test exits.

No model API credential is available to this workflow. It therefore performs
deterministic build, boot, installation, security-invariant, and UI tests and
uploads serial evidence; it does **not** claim to be an autonomous LLM that
rewrites arbitrary source code. LLM-driven repair would require a separately
authorized model provider credential and a tightly scoped, reviewable
write/PR-creation workflow. Model-generated changes must never be executed
with production secrets or merged automatically.

## What this does not prove

- The guest integration target is x86/64. It does not prove that the package
  runs on every router architecture.
- QEMU does not emulate the Google WiFi AC-1304/IPQ4019 radio, flash wear,
  vendor bootloader, or physical WAN/carrier behavior.
- It does not prove real-world VPN egress, DNS leak prevention, carrier DPI
  bypass, hardware throughput, or physical-device failover.
- It does not make an absolute "unhackable" security claim. Security still
  depends on source review, dependency updates, least-privilege ACLs, threat
  modelling, and testing on representative physical hardware.

A green result means the tested release image booted and the tested package
format installed, automatically bootstrapped `dnsmasq-full`, installed the
official LuCI framework, served the main views/modules and Zirgozar route over
HTTP, and returned a live rpcd health response in that isolated guest. It must not be
described as physical-router acceptance or complete production certification.
