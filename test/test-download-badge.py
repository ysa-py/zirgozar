#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-or-later
"""Regression: an empty release list is NOT APPLICABLE, a broken API still fails."""
import importlib.util
import io
import contextlib
import os
import tempfile
from pathlib import Path

path = Path(__file__).resolve().parents[1] / ".github/scripts/download_badge.py"
spec = importlib.util.spec_from_file_location("download_badge", path)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

def run(pages_fn):
    mod.pages = pages_fn
    out = io.StringIO()
    with contextlib.redirect_stdout(out):
        rc = mod.main()
    return rc, out.getvalue()

os.environ["GITHUB_REPOSITORY"] = "example/fork"
BADGE = path.resolve().parents[1] / "badges" / "downloads.svg"
ORIGINAL = BADGE.read_bytes() if BADGE.exists() else None
with tempfile.TemporaryDirectory() as tmp:
    os.environ["GITHUB_STEP_SUMMARY"] = str(Path(tmp) / "summary.md")

    # no releases at all -> successful no-op that says so
    rc, text = run(lambda url: iter([]))
    assert rc == 0 and "NOT APPLICABLE" in text, text
    assert "NOT APPLICABLE" in Path(os.environ["GITHUB_STEP_SUMMARY"]).read_text()

    # only drafts count as no public release
    rc, text = run(lambda url: iter([{"draft": True, "assets": []}]))
    assert rc == 0 and "NOT APPLICABLE" in text

    # real releases are summed
    rel = [{"draft": False, "assets": [{"download_count": 3}, {"download_count": 4}]},
           {"draft": False, "assets": [{"download_count": 5}]}]
    assert mod.total_downloads.__name__ == "total_downloads"
    rc, text = run(lambda url: iter(rel))
    assert rc == 0 and "Total downloads: 12" in text, text

    # an invalid count is still an error, never silently accepted
    try:
        run(lambda url: iter([{"draft": False, "assets": [{"download_count": -1}]}]))
        raise SystemExit("negative count accepted")
    except ValueError:
        pass

    # an API failure still propagates
    def boom(url):
        raise OSError("network down")
        yield
    try:
        run(boom)
        raise SystemExit("API failure swallowed")
    except OSError:
        pass
if ORIGINAL is None:
    BADGE.unlink(missing_ok=True)
else:
    BADGE.write_bytes(ORIGINAL)
print("Download badge: empty release list is not applicable; real failures still fail")
