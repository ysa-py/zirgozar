#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-or-later
"""Unit tests for local hashing and strict digest parsing (no network required)."""

import importlib.util
import tempfile
import unittest
from pathlib import Path

MODULE = Path(__file__).resolve().parents[1] / "build" / "verify-github-release-asset.py"
SPEC = importlib.util.spec_from_file_location("release_asset_verifier", MODULE)
assert SPEC and SPEC.loader
VERIFIER = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(VERIFIER)


class VerifyReleaseAssetTests(unittest.TestCase):
    def test_hash_matches_exact_bytes(self):
        with tempfile.TemporaryDirectory() as directory:
            target = Path(directory) / "asset.bin"
            target.write_bytes(b"zirgozar release asset")
            digest = VERIFIER.file_digest(target)
            self.assertTrue(VERIFIER.verify_file(target, digest))
            self.assertFalse(VERIFIER.verify_file(target, "0" * 64))

    def test_rejects_malformed_digest(self):
        with tempfile.TemporaryDirectory() as directory:
            target = Path(directory) / "asset.bin"
            target.write_bytes(b"data")
            with self.assertRaises(VERIFIER.VerificationError):
                VERIFIER.verify_file(target, "not-a-sha256")

    def test_rejects_path_without_asset_name(self):
        with self.assertRaises(VERIFIER.VerificationError):
            VERIFIER.release_digest("../other/repo", "v1.0.0", "asset.zip")


if __name__ == "__main__":
    unittest.main()
