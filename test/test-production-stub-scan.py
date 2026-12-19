#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-or-later
import importlib.util
import tempfile
import unittest
from pathlib import Path

MODULE = Path(__file__).resolve().parents[1] / ".github/scripts/check-production-stubs.py"
SPEC = importlib.util.spec_from_file_location("production_stub_scan", MODULE)
assert SPEC and SPEC.loader
SCANNER = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(SCANNER)

class ScannerTests(unittest.TestCase):
    def test_clean_text_and_binary_payload_pass(self):
        with tempfile.TemporaryDirectory() as tmp:
            root=Path(tmp); (root/"script.sh").write_text("#!/bin/sh\\necho ready\\n")
            (root/"core.bin").write_bytes(b"\\x00\\x01xray-core\\x02")
            self.assertEqual(SCANNER.scan([root]), [])

    def test_flags_fake_mode_in_binary(self):
        with tempfile.TemporaryDirectory() as tmp:
            root=Path(tmp); (root/"core").write_bytes(b"\\x00FAKE_MODE=1\\x00")
            self.assertTrue(any("test-only runtime flag" in p for p in SCANNER.scan([root])))

    def test_flags_unimplemented_macro(self):
        with tempfile.TemporaryDirectory() as tmp:
            root=Path(tmp); (root/"core.rs").write_text("fn route() { unimplemented!() }")
            self.assertTrue(any("unfinished implementation marker" in p for p in SCANNER.scan([root])))

    def test_flags_not_implemented_message(self):
        with tempfile.TemporaryDirectory() as tmp:
            root=Path(tmp); (root/"message.txt").write_text("feature not implemented")
            self.assertTrue(any("unfinished implementation marker" in p for p in SCANNER.scan([root])))

    def test_flags_mock_stub_fake_word(self):
        with tempfile.TemporaryDirectory() as tmp:
            root=Path(tmp); (root/"helper").write_text("# fake success path")
            self.assertTrue(any("mock/stub/fake" in p for p in SCANNER.scan([root])))

    def test_missing_payload_fails(self):
        with tempfile.TemporaryDirectory() as tmp:
            missing=Path(tmp)/"absent"
            self.assertTrue(SCANNER.scan([missing]))

if __name__ == "__main__":
    unittest.main()
