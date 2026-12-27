#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Exercise report discovery and kernel classification through the reader CLIs."""

import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


SCRIPTS = Path(__file__).resolve().parents[1]
SUFFIX = ".sbom-cve-check.yocto.json"
SPDX = ".sbom-cve-check.spdx.json"
BOARDS = (
    ("rzv2l", "smarc-rzv2l", "linux-renesas"),
    ("ventuno-q", "ventuno-q", "linux-qcom"),
    ("raspberrypi5", "raspberrypi5", "linux-edge-mainline"),
)


class ReadersTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)

    def cli(self, name, *args, ok=True):
        result = subprocess.run([sys.executable, SCRIPTS, name, *args], cwd=self.root,
                                capture_output=True, text=True, timeout=10)
        if ok:
            self.assertEqual(result.returncode, 0, result.stderr)
            return result.stdout
        self.assertNotEqual(result.returncode, 0)
        return result.stderr

    def image(self, board, machine, recipe, tier="dev", stamp="20260101000000"):
        deploy = self.root / "build" / board / "tmp" / "deploy"
        directory = deploy / "images" / machine
        directory.mkdir(parents=True, exist_ok=True)
        (deploy / "sbom-cve-check" / "databases").mkdir(parents=True, exist_ok=True)
        stem = f"edge-image-{tier}-{machine}.rootfs-{stamp}"
        # The same CVE under a kernel and userland recipe must remain on both lists.
        packages = [
            {"name": name, "issue": [{"id": cve, "status": "Unpatched"}]}
            for name, cve in ((recipe, "CVE-2026-1234"),
                              ("linux-firmware", "CVE-2026-1234"),
                              ("linux-libc-headers", "CVE-2026-2345"))
        ]
        report = directory / (stem + SUFFIX)
        report.write_text(json.dumps({"version": "1", "package": packages}))
        (directory / (stem + SPDX)).write_text(json.dumps({"@graph": []}))
        matches = [
            {"artifact": {"name": pkg["name"]},
             "vulnerability": {"id": "CVE-2026-3456", "severity": "High"}}
            for pkg in packages
        ]
        (directory / (stem + ".grype.json")).write_text(json.dumps({"matches": matches}))
        return report

    def test_scoped_readers_and_shared_ids(self):
        for board, machine, recipe in BOARDS:
            report = self.image(board, machine, recipe)
            with self.subTest(board=board):
                opts = ("--board", board, "--image", "dev")
                summary = self.cli("report", *opts)
                self.assertIn(report.name, summary)
                self.assertRegex(summary, rf"kernel\s+1  \({recipe}\)")
                self.assertRegex(summary, r"userland/other\s+2")
                grouped = self.cli("report", *opts, "--group", "--all")
                self.assertIn("2 distinct CVEs", grouped)
                self.assertIn("linux-firmware", grouped)
                self.assertNotIn(f"  {recipe} ", grouped)
                shared = self.cli("report", *opts, "--group", "--all", "--kernel")
                self.assertEqual(shared.count("CVE-2026-1234"), 1)
                self.assertIn(f"  {recipe} ", shared)
                self.assertIn("linux-firmware", shared)
                reconcile = self.cli("reconcile", *opts)
                self.assertRegex(reconcile, r"TOTAL\s+1\s+2\s+3")
                self.assertIn(report.name.removesuffix(SUFFIX) + SPDX,
                              self.cli("sbom", *opts))
        for name in ("report", "reconcile", "sbom"):
            self.assertIn("multiple board/image", self.cli(name, ok=False))

    def test_multiple_license_expressions(self):
        path = self.root / "sample.spdx.json"
        pkg = "https://example.org/spdxdocs/recipe1/pkg"
        graph = [{"type": "software_Package", "spdxId": pkg},
                 {"type": "Relationship", "relationshipType": "hasDeclaredLicense",
                  "from": pkg, "to": ["first", "second"]}]
        for key, expr in (("first", "MIT"), ("second", "GPL-3.0-only")):
            graph.append({"type": "simplelicensing_LicenseExpression", "spdxId": key,
                          "simplelicensing_licenseExpression": expr})
        path.write_text(json.dumps({"@graph": graph}))
        csv = self.root / "licenses.csv"
        summary = self.cli("sbom", "-i", path, "--csv", csv)
        self.assertRegex(summary, r"copyleft-strong\s+1")
        self.assertIn("GPL-3.0-only | MIT,copyleft-strong,HIGH", csv.read_text())

    def test_release_commands(self):
        for command in ("archive", "refresh", "calibrate", "monitor"):
            self.assertIn("usage:", self.cli(command, "--help"))

    def test_newer_image_without_a_scan(self):
        old = self.image(*BOARDS[0])
        prefix = "edge-image-{}-smarc-rzv2l.rootfs-20260201000000.manifest"
        old.with_name(prefix.format("prod")).touch()
        self.assertIn(old.name, self.cli("report"))
        old.with_name(prefix.format("dev")).touch()
        for command in ("report", "sbom", "reconcile"):
            self.assertIn("newer image", self.cli(command, ok=False))
        self.assertIn(old.name, self.cli("report", "-i", old))

    def test_build_stamp_and_companions(self):
        old = self.image(*BOARDS[0])
        latest = self.image(*BOARDS[0], stamp="20260201000000")
        alias = old.with_name("edge-image-dev-smarc-rzv2l.rootfs" + SUFFIX)
        alias.symlink_to(old.name)
        self.assertIn(latest.name, self.cli("report"))
        self.assertIn(old.name, self.cli("report", "-i", alias))
        self.image(*BOARDS[0], tier="prod")
        self.assertIn("multiple board/image", self.cli("report", "--board", "rzv2l", ok=False))
        self.assertIn(latest.name, self.cli("report", "--image", "dev"))
        moved = self.root / "archived.json"
        moved.write_bytes(old.read_bytes())
        self.assertIn("2 distinct CVEs", self.cli("report", "-i", moved, "--group"))
        scan = latest.with_name(latest.name.removesuffix(SUFFIX) + ".grype.json")
        legacy = self.root / "build" / "scans" / "grype-scan-1.json"
        legacy.parent.mkdir()
        scan.rename(legacy)
        self.assertIn("Pass --grype for this image",
                      self.cli("reconcile", "--yocto", latest, ok=False))
        self.assertRegex(self.cli("reconcile", "--yocto", latest, "--grype", legacy),
                         r"TOTAL\s+1\s+2\s+3")


if __name__ == "__main__":
    unittest.main()
