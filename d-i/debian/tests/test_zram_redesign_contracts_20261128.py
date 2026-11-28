"""Pure source contracts for the zram single-writer redesign.

This test reads repository data only. Runtime zram, sysfs, block devices,
systemd, and host package state are deliberately outside its boundary.
"""
from __future__ import annotations

import json
from pathlib import Path
import unittest


ROOT = Path(__file__).resolve().parents[1]


class ZramRedesignContractTests(unittest.TestCase):
    def test_capability_fixture_covers_full_partial_and_degraded_paths(self):
        fixture = json.loads((ROOT / "tests/fixtures/zram-capability-matrix-20261128.json").read_text())
        self.assertEqual(fixture["format"], 2)
        self.assertEqual({case["expected_fallback"] for case in fixture["cases"]},
                         {"native", "primary-only", "degraded"})

    def test_lifecycle_fixture_covers_identity_safety_cases(self):
        fixture = json.loads((ROOT / "tests/fixtures/zram-lifecycle-identity-20261128.json").read_text())
        names = {item["name"] for item in fixture["scenarios"]}
        self.assertIn("fresh-dedicated-provision", names)
        self.assertIn("matching-active-reconcile", names)
        self.assertIn("changed-device-number", names)

    def test_operation_fixture_distinguishes_retryable_errors(self):
        fixture = json.loads((ROOT / "tests/fixtures/zram-operation-outcomes-20261128.json").read_text())
        retryable = [item for item in fixture["outcomes"] if item["retryable"]]
        self.assertEqual([item["errno"] for item in retryable], [11])
        self.assertIn("one bounded retry", fixture["rules"]["eagain"])

    def test_wear_fixture_preserves_lifetime_across_kernel_reset(self):
        fixture = json.loads((ROOT / "tests/fixtures/zram-wear-ledger-reversions-20261128.json").read_text())
        reset_case = next(case for case in fixture["cases"] if case["name"] == "zram-reset-counter-rewind")
        self.assertTrue(reset_case["expected"]["reset_generation_incremented"])
        self.assertEqual(reset_case["expected"]["lifetime_pages"], 172)

    def test_controller_is_the_only_staged_policy_writer(self):
        foundation = (ROOT / "scripts/common/system-foundation.sh").read_text()
        late = (ROOT / "scripts/late/zram-swap.sh").read_text()
        self.assertIn("zram-controller.service", foundation)
        self.assertIn("zram-controller.service", late)
        self.assertNotIn("zram-idle-writeback.timer", foundation)
        self.assertNotIn("zram-cold-tier.timer", late)

    def test_controller_alias_has_one_owner(self):
        controller = (ROOT / "hooks/target/etc/systemd/common/system/zram-controller.service.tmpl").read_text()
        compatibility = (ROOT / "hooks/target/etc/systemd/common/system/zram-writebackd.service.tmpl").read_text()
        self.assertNotIn("Alias=zram-writebackd.service", controller)
        self.assertIn("ExecStart=/bin/true", compatibility)

    def test_policy_reaches_authoritative_block_state_scan(self):
        policy = (ROOT / "hooks/target/usr/local/lib/common/perl5/site_perl/zram-writeback/Zram/Policy.pm").read_text()
        self.assertIn("scan_block_state => $scan_block_state", policy)
        self.assertIn("targeted_writeback", (ROOT / "hooks/target/usr/local/lib/common/perl5/site_perl/zram-writeback/Zram/Capabilities.pm").read_text())

    def test_cpu_threshold_and_working_set_guard_are_shared(self):
        pressure = (ROOT / "hooks/target/usr/local/lib/common/perl5/site_perl/zram-writeback/Zram/Pressure.pm").read_text()
        policy = (ROOT / "hooks/target/usr/local/lib/common/perl5/site_perl/zram-writeback/Zram/Policy.pm").read_text()
        self.assertIn("ZRAM_CPU_PSI_SOME_AVG10_THRESHOLD_UNITS", pressure)
        self.assertIn("!$opts{working_set_guard}", policy)

    def test_runtime_backing_path_has_no_wipefs(self):
        backing = (ROOT / "hooks/target/usr/local/lib/common/perl5/site_perl/zram-writeback/Zram/Setup/BackingDevice.pm").read_text()
        provision = backing.split("sub provision", 1)[1].split("sub wait_until_ready", 1)[0]
        prepare = backing.split("sub prepare", 1)[1].split("sub provision", 1)[0]
        self.assertIn("wipefs", provision)
        self.assertNotIn("wipefs", prepare)

    def test_profiles_are_canonical_and_suite_class_pairs_exist(self):
        policy = json.loads((ROOT / "hosts/profiles/zram-policy.json").read_text())
        selection = json.loads((ROOT / "catalog/selection.json").read_text())
        selected = {profile["id"] for profile in selection["profiles"]}
        self.assertTrue(all(profile in policy["profiles"] or profile in policy["aliases"] for profile in selected))
        for profile in selected:
            family = "server" if "-srv-" in profile else "desktop"
            source = (ROOT / f"hosts/profiles/{family}/{profile}.env").read_text()
            self.assertNotRegex(source, r"^ZRAM_[A-Z0-9_]+=", profile)
        required = {
            "f2fs-de-x360g2", "f2fs-srv-x360g2", "f2fs-de-x360g3", "f2fs-srv-x360g3",
            "f2fs-de-hp14g7", "f2fs-srv-hp14g7", "f2fs-de-300e", "f2fs-srv-300e",
            "btrfs-de-hp8570", "btrfs-srv-hp8570", "f2fs-de-hp8570", "f2fs-srv-hp8570",
        }
        self.assertTrue(required <= set(policy["profiles"]))
        for suite in ("forky", "trixie"):
            for role in ("desktop", "server"):
                class_root = ROOT.parent / suite / "classes/class-profile" / role
                for profile in required:
                    if ("-de-" in profile) != (role == "desktop"):
                        continue
                    self.assertTrue((class_root / f"{profile}.cfg").is_file())


if __name__ == "__main__":
    unittest.main()
