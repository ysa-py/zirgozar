#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-or-later
import importlib.util
import unittest
from pathlib import Path
MODULE = Path(__file__).with_name("collect-openwrt-summary.py")
SPEC = importlib.util.spec_from_file_location("openwrt_summary", MODULE)
assert SPEC and SPEC.loader
SUMMARY = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(SUMMARY)
START, END = "START_MARKER", "END_MARKER"

class SummaryTests(unittest.TestCase):
    def test_extracts_summary_verbatim(self):
        value = "\n".join(["noise", START, "PASS: booted official OpenWrt 25.12.6 x86_64 system image", "PASS: installed package", "RESULT: PASS", END, ""])
        self.assertEqual(SUMMARY.extract(value, START, END), "PASS: booted official OpenWrt 25.12.6 x86_64 system image\nPASS: installed package\nRESULT: PASS\n")
    def test_rejects_missing_marker(self):
        with self.assertRaises(ValueError): SUMMARY.extract("no markers", START, END)
    def test_rejects_missing_result(self):
        with self.assertRaises(ValueError): SUMMARY.extract(f"{START}\nPASS: booted official OpenWrt 25.12.6 x86_64 system image\n{END}", START, END)
    def test_rejects_pass_after_failure(self):
        with self.assertRaises(ValueError): SUMMARY.extract(f"{START}\nFAIL: package install\nRESULT: PASS\n{END}", START, END)

if __name__ == "__main__":
    unittest.main()
