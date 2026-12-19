# OpenWrt acceptance-agent guardrails

This directory contains guest acceptance scenarios only. The single release
pipeline remains `.github/workflows/release.yml`; do not add another
OpenWrt workflow.

- Preserve every existing check. Add scenarios under `custom/*.sh`; never
  change an existing check or `ignore.regex` to make a run green.
- Every scenario emits explicit `PASS:`, justified `WARN:`, or `FAIL:`
  lines. The guest summary ends in exactly one `RESULT: PASS` or
  `RESULT: FAIL` line.
- Do not use fake/mock endpoints or success stand-ins in guest scenarios.
  Any fake API or runner fixture belongs under test-only directories.
- Never print credentials or key material. The signed APK scenario transfers
  only the public key for the package built in the same CI run.
- A QEMU result validates the emulated x86_64 guest only. It is not physical
  Gale/IPQ4019 evidence and cannot reproduce Iran-side DPI.
- Keep the existing package contract: main packages are `zirgozar-*.apk`
  and `zirgozar_*_x86_64.ipk`. The `luci-app-zirgozar` compatibility
  package intentionally does not contain the UI.
