#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Regression checks for kernel CVE evidence readers."""

from pathlib import Path
import sys
import unittest

SCRIPTS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS))
import kernel


class KernelEvidenceTests(unittest.TestCase):
    def test_inventory(self):
        vmlinux = "boot/vmlinux-6.18.63"
        module = "usr/lib/modules/6.18.63/kernel/example.ko"
        good = {vmlinux: ["/usr/src/kernel/init/main.c"],
                module: ["/usr/src/kernel/drivers/example.c"]}
        check = kernel.check_sources
        self.assertEqual(check(good, "6.18.63", {module}), 1)
        for data in ({module: []}, {vmlinux: []},
                     {module: ["/usr/src/kernel/example.mod.c"]},
                     {vmlinux: ["/usr/src/kernel/other.c"]}):
            with self.assertRaises(SystemExit):
                check(good | data, "6.18.63", {module})
        with self.assertRaises(SystemExit):
            check(good, "6.18.63", {module, "missing.ko"})
        with self.assertRaises(SystemExit):
            check(good, "6.18.64", {module})

    def test_versions(self):
        normalize = kernel.normalized_version
        for version in ("6.12.59-cip14", "6.18.63"):
            cpe = f"cpe:2.3:*:*:linux_kernel:{version}:*:*:*:*:*:*:*"
            package = {"cpes": [cpe], "version": version + "+gitAUTOINC+0123"}
            self.assertEqual(normalize(package), version.split("-")[0])
            for cpes in ([], [cpe, cpe.replace(version, "6.18.99")],
                         [cpe.replace(version, "6.18.99")], [cpe.replace(version, "*")]):
                with self.assertRaises(SystemExit):
                    normalize(dict(package, cpes=cpes))

    def test_provider(self):
        for board, recipe in kernel.BOARD_KERNELS.items():
            pkg = {"name": recipe}
            select = kernel.kernel_package
            self.assertEqual(select({"version": "1", "package": [pkg]}, board), pkg)
            for packages in ([], [pkg, pkg], [{"name": "linux-firmware"}]):
                with self.assertRaises(SystemExit):
                    select({"version": "1", "package": packages}, board)

    def test_duplicate_issue(self):
        with self.assertRaises(SystemExit):
            kernel.findings({"issue": [{"id": "test", "status": "Ignored"}] * 2})


if __name__ == "__main__":
    unittest.main()
