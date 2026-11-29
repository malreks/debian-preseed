"""Static APT contract for the Clang 21 runtime dependency."""
from __future__ import annotations

from pathlib import Path as _IsolationPath
import sys as _isolation_sys

_isolation_sys.path.insert(0, str(_IsolationPath(__file__).resolve().parents[3] / "tools"))
_isolation_sys.path.insert(0, "/workspace/repository/tools")
from isolation import require_test_isolation as _require_test_isolation
_isolation_sys.path.pop(0)
_require_test_isolation()

from payload_fixture import read_text as payload_read_text
import unittest


ROOT = _IsolationPath(__file__).resolve().parents[1]


class Clang21RuntimeSelectionTests(unittest.TestCase):
    def test_every_clang21_profile_selects_matching_libllvm21(self):
        roles = (
            "role/desktop/medium.cfg",
            "role/desktop/full.cfg",
            "role/server/devops.cfg",
        )
        for suite in ("forky", "trixie"):
            suffix = "/trixie-backports" if suite == "trixie" else ""
            for role in roles:
                text = payload_read_text(ROOT / suite / "classes/class-select" / role)
                self.assertIn(f"clang-21{suffix}", text)
                self.assertIn(f"libllvm21{suffix}", text)


if __name__ == "__main__":
    unittest.main()
