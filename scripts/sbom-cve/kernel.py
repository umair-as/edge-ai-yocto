# SPDX-License-Identifier: MIT
"""Check kernel source coverage, normalize a report copy or compare kernel findings."""

from collections import Counter
import json
from pathlib import Path
import re
import subprocess

from reports import BOARD_KERNELS, BOARD_MACHINES, die, load


def check_sources(data, release, module_paths):
    """Check the pre-strip inventory, including modules outside the rootfs."""
    kernel = f"boot/vmlinux-{release}"
    prefix = f"usr/lib/modules/{release}/"
    if not isinstance(data, dict) or kernel not in data:
        die(f"missing {kernel} in debug sources")
    modules = {key for key in data if key.endswith(".ko")}
    if not modules or any(not key.startswith(prefix) for key in modules):
        die(f"missing modules or mismatched kernel release for {release}")
    if modules != module_paths:
        die(f"module inventory differs from do_install ({len(module_paths - modules)} missing, "
            f"{len(modules - module_paths)} extra)")
    empty = [key for key in [kernel, *sorted(modules)]
             if not isinstance(data[key], list) or not any(
                 isinstance(path, str) and path.startswith("/usr/src/kernel/")
                 and path.endswith((".c", ".S", ".s", ".rs")) and not path.endswith(".mod.c")
                 for path in data[key])]
    if empty:
        die(f"{len(empty)} binaries lack kernel source paths, including {empty[0]}")
    if "/usr/src/kernel/init/main.c" not in data[kernel]:
        die("vmlinux lacks init/main.c")
    return len(modules)


def sources(args):
    tmp = Path("build", args.board, "tmp")
    recipe = BOARD_KERNELS[args.board]
    path = tmp / "pkgdata" / BOARD_MACHINES[args.board] / "debugsources" / (
        recipe + "-debugsources.json.zstd")
    data = json.loads(subprocess.check_output(["zstd", "-dc", "--", str(path)]))
    images = list(tmp.glob(f"work/*/{recipe}/*/image/boot/vmlinux-*"))
    if len(images) != 1:
        die(f"expected one installed vmlinux for {recipe}, found {len(images)}")
    kernel = images[0]
    release = kernel.name.removeprefix("vmlinux-")
    image = kernel.parents[1]
    if any(image.rglob("*.ko.xz")) or any(image.rglob("*.ko.zst")) or any(image.rglob("*.ko.gz")):
        die("cannot validate compressed modules against the uncompressed inventory")
    modules = {str(p.relative_to(image)) for p in image.rglob("*.ko") if p.is_file()}
    count = check_sources(data, release, modules)
    print(f"{recipe} {release}: vmlinux and {count} modules have kernel source paths")


def kernel_package(report, board):
    if report.get("version") != "1":
        die("expected Yocto CVE report version 1")
    packages = [p for p in report["package"] if p["name"] in BOARD_KERNELS.values()]
    if len(packages) != 1 or packages[0]["name"] != BOARD_KERNELS[board]:
        die(f"expected exactly one kernel provider, {BOARD_KERNELS[board]}")
    return packages[0]


def normalized_version(package):
    versions = {parts[5] for cpe in package["cpes"] if
                (parts := cpe.split(":"))[:2] == ["cpe", "2.3"]
                and len(parts) == 13 and parts[4] == "linux_kernel"}
    if len(versions) != 1:
        die("expected one linux_kernel CPE version")
    version = versions.pop()
    match = re.fullmatch(r"(\d+\.\d+\.\d+)(?:-cip\d+)?", version)
    if not match or package["version"].split("+", 1)[0] != version:
        die("unsupported or inconsistent CPE and recipe versions")
    return match[1]


def findings(package):
    result = {}
    for entry in package["issue"]:
        key = entry["id"]
        if key in result:
            die(f"duplicate kernel issue {key}")
        result[key] = entry["status"]
    if not result:
        die("empty kernel report")
    return result


def run(args):
    if args.action == "sources":
        sources(args)
        return
    report = load(args.report)
    kernel = kernel_package(report, args.board)
    if args.action == "normalize":
        kernel["version"] = normalized_version(kernel)
        with args.output.open("x") as stream:
            json.dump(report, stream)
        return
    other = kernel_package(load(args.after), args.board)
    if kernel["version"] != other["version"]:
        die("kernel recipe versions differ")
    before, after = findings(kernel), findings(other)
    changes = Counter()
    for key in sorted(before.keys() | after.keys()):
        pair = before.get(key, "absent"), after.get(key, "absent")
        changes[pair] += 1
        if args.list and pair[0] != pair[1]:
            print(key, *pair, sep="\t")
    for (old, new), count in sorted(changes.items()):
        print(f"{old} -> {new}: {count}")
