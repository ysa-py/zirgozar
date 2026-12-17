#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-or-later
"""Exercise the router-side Ucode HMAC signer against an independent Python vector."""
import base64
import hashlib
import hmac
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import time


def b64url(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).decode("ascii").rstrip("=")


def main() -> int:
    if len(sys.argv) != 3:
        raise SystemExit("usage: test-gt-auth-ucode.py UCODE_BIN UCODE_MODULE_DIR")
    ucode = sys.argv[1]
    module_dir = sys.argv[2]
    script = Path(__file__).resolve().parents[1] / "package/zirgozar/files/zgz-gt-auth"
    key = bytes(range(32))
    key_text = b64url(key)
    request_id = "vector-request-id-0001"
    body = b'{"cc":"US","provider":"vpngate"}'

    with tempfile.TemporaryDirectory(prefix="zgz-gt-auth-") as tmp:
        root = Path(tmp)
        root.chmod(0o700)
        keyfile = root / "command.key"
        keyfile.write_text(key_text, encoding="ascii")
        keyfile.chmod(0o600)

        # Read the clock just before the signer calls. ucode's time() has
        # one-second resolution, so the +60s boundary can become a valid 59s
        # window if a second ticks between this read and the signer check.
        now_seconds = int(time.time())
        expiry = (now_seconds + 30) * 1000

        def invoke(route="/x", ident=request_id, expires=expiry, payload=body, key_path=keyfile):
            return subprocess.run(
                [ucode, "-L", module_dir, str(script), str(key_path), route, ident, str(expires)],
                input=payload, stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False,
            )

        result = invoke()
        assert result.returncode == 0, result.stderr.decode("utf-8", "replace")
        assert result.stderr == b"", result.stderr
        headers = json.loads(result.stdout)
        digest = hashlib.sha256(body).hexdigest()
        canonical = f"POST\n/x\n{request_id}\n{expiry}\n{digest}".encode("utf-8")
        expected = b64url(hmac.new(key, canonical, hashlib.sha256).digest())
        assert headers == {"requestId": request_id, "expiresAt": expiry, "signature": expected}
        assert key_text.encode() not in result.stdout + result.stderr
        assert body not in result.stdout + result.stderr

        for args in [
            {"route": "/admin"},
            {"ident": "bad-id"},
            {"expires": now_seconds * 1000},
            # Use a clearly out-of-window value, not the +60s boundary:
            # one clock tick would make +60s a valid 59s remaining window.
            {"expires": (now_seconds + 120) * 1000},
            {"payload": b"x" * 4097},
            {"payload": b"x" * (4 * 1024 * 1024)},
        ]:
            failed = invoke(**args)
            assert failed.returncode != 0, args
            assert failed.stdout == b"", (args, failed.stdout)

        keyfile.chmod(0o644)
        failed = invoke()
        assert failed.returncode != 0 and failed.stdout == b"", "group/world-readable key must fail closed"
        keyfile.chmod(0o600)

        unsafe_dir = root / "unsafe"
        unsafe_dir.mkdir()
        unsafe_key = unsafe_dir / "command.key"
        unsafe_key.write_text(key_text, encoding="ascii")
        unsafe_key.chmod(0o600)
        unsafe_dir.chmod(0o777)
        failed = invoke(key_path=unsafe_key)
        assert failed.returncode != 0 and failed.stdout == b"", "world-writable key directory must fail closed"

        real_parent = root / "real" / "nested"
        real_parent.mkdir(parents=True)
        ancestor_key = real_parent / "command.key"
        ancestor_key.write_text(key_text, encoding="ascii")
        ancestor_key.chmod(0o600)
        parent_link = root / "parent-link"
        parent_link.symlink_to(root / "real", target_is_directory=True)
        failed = invoke(key_path=parent_link / "nested" / "command.key")
        assert failed.returncode != 0 and failed.stdout == b"", "symlink in an ancestor directory must fail closed"
        failed = invoke(key_path=real_parent / ".." / "nested" / "command.key")
        assert failed.returncode != 0 and failed.stdout == b"", "parent traversal components must fail closed"

        keyfile.unlink()
        keyfile.symlink_to("/etc/passwd")
        failed = invoke()
        assert failed.returncode != 0 and failed.stdout == b"", "symlink key must fail closed"

    print("router Ucode HMAC signer: deterministic vector and 11 fail-closed cases passed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
