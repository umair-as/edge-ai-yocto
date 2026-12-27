# SPDX-License-Identifier: MIT
"""Read sbom-cve-check outputs or monitor archived releases."""

import argparse
from pathlib import Path
import subprocess

import grype
import kernel
import monitor
import reports


def reader(commands, name, help_text, fn):
    parser = commands.add_parser(name, help=help_text, description=help_text)
    parser.set_defaults(fn=fn)
    flags = ["-i", "--input"]
    if name == "reconcile":
        flags.append("--yocto")
    parser.add_argument(*flags,
                        dest="report", metavar="FILE", help="use a specific report")
    parser.add_argument("--board", choices=sorted(reports.BOARD_KERNELS))
    parser.add_argument("--image", choices=reports.IMAGE_TIERS)
    return parser


def main():
    parser = argparse.ArgumentParser(prog="python3 scripts/sbom-cve", description=__doc__)
    commands = parser.add_subparsers(dest="cmd", required=True)
    ap = reader(commands, "report", "summarise CVEs or group matches by ID", reports.report)
    ap.add_argument("--status", default="Unpatched",
                    help="issue status to report (default Unpatched; * for any)")
    ap.add_argument("--top", type=int, default=25, help="rows in listing")
    ap.add_argument("--all", action="store_true", help="list every matching row")
    ap.add_argument("--kernel", action="store_true",
                    help="include kernel recipes in the listing")
    ap.add_argument("--csv", help="write full issue dump to this CSV path")
    mode = ap.add_mutually_exclusive_group()
    mode.add_argument("--group", action="store_true", help="rank distinct CVEs with all matching recipes")
    mode.add_argument("--cve-status", action="store_true",
                    help="emit CVE_STATUS[...] scaffold grouped by recipe")
    ap.add_argument("--year", type=int,
                    help="build year for the future-dated flag (default: today)")

    ap = reader(commands, "sbom", "list packages and licenses", reports.sbom)
    ap.add_argument("--top", type=int, default=25, help="license rows to show")
    ap.add_argument("--all", action="store_true", help="show every license")
    ap.add_argument("--csv", help="write package/license/download CSV to path")

    ap = reader(commands, "reconcile", "compare with a Grype scan", grype.reconcile_report)
    ap.add_argument("--grype", help="Grype JSON for this root filesystem")
    ap.add_argument("--top", type=int, default=40, help="rows per listing")
    ap.add_argument("--new-csv", help="write all NEW findings to this CSV")
    ap.add_argument("--irrecon-csv", help="write irreconcilable findings to CSV")

    ap = commands.add_parser("kernel", help="check sources, normalize or compare kernel reports")
    ap.set_defaults(fn=kernel.run)
    ap.add_argument("--board", choices=sorted(reports.BOARD_KERNELS), required=True)
    actions = ap.add_subparsers(dest="action", required=True)
    actions.add_parser("sources", help="compare pkgdata with the installed kernel and modules")
    normalize = actions.add_parser("normalize", help="write a numeric upstream version for CNA analysis")
    normalize.add_argument("report", type=Path)
    normalize.add_argument("output", type=Path)
    compare = actions.add_parser("compare", help="compare kernel statuses, including added and removed IDs")
    compare.add_argument("report", type=Path)
    compare.add_argument("after", type=Path)
    compare.add_argument("--list", action="store_true", help="list every changed ID")

    monitor.register(commands)
    args = parser.parse_args()
    try:
        args.fn(args)
    except (monitor.Fail, OSError, ValueError, KeyError, TypeError, subprocess.CalledProcessError) as exc:
        parser.exit(1, f"{args.cmd}: {exc}\n")


if __name__ == "__main__":
    main()
