"""Static contract checks for the hardened ADB and scrcpy integration."""
from __future__ import annotations

import ast
from pathlib import Path
import unittest


ROOT = Path(__file__).resolve().parents[2]
DEBIAN = ROOT / "debian"
TARGET = DEBIAN / "hooks" / "target"


def read(relative: str) -> str:
    return (DEBIAN / relative).read_text(encoding="utf-8")


class AdbScrcpyHardeningTests(unittest.TestCase):
    def test_archive_limits_and_release_policy_are_authored(self):
        shared = read("hosts/profiles/shared.env")
        scrcpy_profile = read("hosts/profiles/desktop/shared-de.env")
        self.assertIn("ANDROID_PLATFORM_TOOLS_MAXIMUM_ARCHIVE_BYTES", shared)
        self.assertIn("SCRCPY_MAXIMUM_ARCHIVE_BYTES", scrcpy_profile)
        scrcpy = read("scripts/desktop/scrcpy-install.py")
        self.assertIn("github.com/Genymobile/scrcpy/releases/download/", scrcpy)
        self.assertIn("sha256': digest(files[CLIENT])", scrcpy)
        self.assertIn("sha256': digest(files[SERVER])", scrcpy)

    def test_mirror_chain_uses_canonical_wayland_environment(self):
        runtime = (TARGET / "usr/local/lib/desktop/perl5/site_perl/labwc-adb"
                   / "AndroidADB/Runtime.pm").read_text(encoding="utf-8")
        self.assertIn("SDL_VIDEODRIVER=wayland", runtime)
        self.assertNotIn("SDL_VIDEO_DRIVER=wayland", runtime)
        self.assertIn("'--hwdec=auto'", runtime)
        self.assertIn("validate_scrcpy_installation", runtime)

    def test_per_user_endpoint_and_apparmor_transition_are_explicit(self):
        config = (TARGET / "usr/local/lib/desktop/perl5/site_perl/labwc-adb"
                  / "AndroidADB/Config.pm").read_text(encoding="utf-8")
        server = (TARGET / "usr/local/lib/desktop/perl5/site_perl/labwc-adb"
                  / "AndroidADB/ADB/Server.pm").read_text(encoding="utf-8")
        policy = (TARGET / "etc/apparmor.d/desktop/desktop-wrappers.tmpl").read_text(encoding="utf-8")
        self.assertIn("localfilesystem:", config + server)
        self.assertIn("adb-server.sock", config + server + policy)
        self.assertIn("labwc-wayland-app rPx -> labwc-generic-app", policy)
        self.assertIn("network unix stream", policy)
        self.assertIn("ADB_SERVER_PORT", config)

    def test_input_and_display_boundaries_are_present(self):
        validation = (TARGET / "usr/local/lib/desktop/perl5/site_perl/labwc-adb"
                      / "AndroidADB/Validation.pm").read_text(encoding="utf-8")
        transfer = (TARGET / "usr/local/lib/desktop/perl5/site_perl/labwc-adb"
                    / "AndroidADB/ADB/Transfer.pm").read_text(encoding="utf-8")
        self.assertIn("inet_pton(AF_INET6", validation)
        self.assertIn("Downloads", validation)
        self.assertIn("Android", validation)
        self.assertIn("sanitize_display", validation + transfer)
        self.assertIn("enforce_limits", transfer)

    def test_legacy_and_unavailable_capabilities_are_labelled(self):
        menu = (TARGET / "usr/local/bin/desktop/labwc-adb-menu").read_text(encoding="utf-8")
        self.assertIn("confirmed-unencrypted-tcpip-5555", menu)
        self.assertIn("manual-only", menu)
        self.assertNotIn("Flash Official Firmware (Keep Data)", menu)
        self.assertNotIn("Flash Official Firmware (Factory Reset)", menu)

    def test_python_installers_parse(self):
        for relative in (
            "scripts/desktop/android-platform-tools-extract.py",
            "scripts/desktop/scrcpy-install.py",
        ):
            ast.parse(read(relative), filename=relative)


if __name__ == "__main__":
    unittest.main()
