# SPDX-License-Identifier: MIT
"""Select an image and summarize its Yocto CVE or SPDX report."""

import csv
import datetime
import json
import re
import sys
from pathlib import Path


BOARD_KERNELS = {
    "raspberrypi5": "linux-edge-mainline",
    "rzv2l": "linux-renesas",
    "ventuno-q": "linux-qcom",
}
BOARD_MACHINES = {
    "raspberrypi5": "raspberrypi5",
    "rzv2l": "smarc-rzv2l",
    "ventuno-q": "ventuno-q",
}
IMAGE_TIERS = ("base", "dev", "prod")
REPORT_SUFFIX = ".sbom-cve-check.yocto.json"
SPDX_SUFFIX = ".sbom-cve-check.spdx.json"


def die(message):
    raise SystemExit(f"error: {message}")


def load(path):
    try:
        with open(path) as stream:
            return json.load(stream)
    except (OSError, ValueError) as exc:
        die(f"cannot read {path}: {exc}")


def select_report(args, suffix=REPORT_SUFFIX):
    """Select the latest dated report for one board and image tier."""
    if args.report:
        if args.board or args.image:
            die("select an explicit report or use --board/--image")
        return Path(args.report).resolve()

    variants = {}
    for board in (args.board,) if args.board else BOARD_MACHINES:
        machine = BOARD_MACHINES[board]
        directory = Path("build", board, "tmp", "deploy", "images", machine)
        for tier in (args.image,) if args.image else IMAGE_TIERS:
            prefix = f"edge-image-{tier}-{machine}.rootfs"
            dated = prefix + "-" + "[0-9]" * 14 + suffix
            reports = [p for p in directory.glob(dated) if p.is_file() and not p.is_symlink()]
            if reports:
                variants[board, tier] = max(reports).resolve()
            else:
                undated = directory / (prefix + suffix)
                if undated.is_file() and not undated.is_symlink():
                    variants[board, tier] = undated.resolve()
    if not variants:
        die(f"no matching *{suffix} under build/. Pass a report path explicitly.")
    if len(variants) > 1:
        choices = ", ".join(f"{board}/{tier}" for board, tier in variants)
        die(f"multiple board/image reports found ({choices}). Select --board/--image or a report path.")
    (board, tier), path = next(iter(variants.items()))
    # A newer manifest can exist before the scanner finishes or after it fails.
    prefix = f"edge-image-{tier}-{BOARD_MACHINES[board]}.rootfs-"
    manifests = path.parent.glob(prefix + "[0-9]" * 14 + ".manifest")
    latest = max((p.stem for p in manifests if p.is_file()), default="")
    if latest > path.name.removesuffix(suffix):
        die(f"newer image {latest} has no matching scan. Use -i for an older report.")
    return path


def report_kernel_recipes(report):
    """Identify exact recipe names, including providers with no matching issues."""
    return {pkg["name"] for pkg in report.get("package", [])
            if pkg.get("name") in BOARD_KERNELS.values()}


# CISA-style CVSS buckets. Order is the print order.
BUCKETS = [
    ("CRITICAL (9.0-10)", 9.0),
    ("HIGH (7.0-8.9)", 7.0),
    ("MEDIUM (4.0-6.9)", 4.0),
    ("LOW (0.1-3.9)", 0.1),
    ("NO_SCORE", 0.0),
]

def score_of(issue):
    """Best available CVSS, preferring v3 then v4 then v2. 0.0 if none."""
    for key in ("scorev3", "scorev4", "scorev2"):
        try:
            value = float(issue.get(key, 0) or 0)
        except (TypeError, ValueError):
            value = 0.0
        if value > 0:
            return value
    return 0.0


def bucket_of(score):
    for label, floor in BUCKETS:
        if score >= floor and floor > 0:
            return label
    return "NO_SCORE"


def cve_year(cve_id):
    parts = cve_id.split("-")
    if len(parts) >= 2 and parts[1].isdigit():
        return int(parts[1])
    return 0


def cve_iter(data, status):
    """Yield (package, issue) for issues matching status ('*' for any)."""
    if data.get("version") != "1":
        die("unexpected cve-check format version: %r" % data.get("version"))
    for pkg in data.get("package", []):
        for issue in pkg.get("issue", []):
            if status == "*" or issue.get("status") == status:
                yield pkg, issue


def write_cve_csv(path, rows):
    with open(path, "w", newline="") as f:
        w = csv.writer(f)
        w.writerow(["layer", "package", "version", "cve", "status",
                    "scorev2", "scorev3", "scorev4", "severity", "detail",
                    "vectorString", "description", "link"])
        for pkg, issue in rows:
            w.writerow([
                pkg.get("layer", ""), pkg["name"], pkg.get("version", ""),
                issue["id"], issue.get("status", ""),
                issue.get("scorev2", ""), issue.get("scorev3", ""),
                issue.get("scorev4", ""), bucket_of(score_of(issue)),
                issue.get("detail", ""), issue.get("vectorString", ""),
                issue.get("description", ""), issue.get("link", ""),
            ])


def emit_cve_status(rows, status):
    """Scaffold CVE_STATUS[...] lines grouped by recipe for hand triage."""
    by_recipe = {}
    for pkg, issue in rows:
        by_recipe.setdefault(pkg["name"], []).append(issue)
    print("\n# CVE_STATUS scaffold for status=%s." % status)
    print("# Fill each <reason> after triage. Valid statuses: ignored, "
          "not-applicable-config,")
    print("# not-applicable-platform, fixed-version, upstream-wontfix, "
          "cpe-incorrect, disputed.")
    print("# Per-recipe lines go in that recipe's bbappend; distro-wide "
          "false positives")
    print("# go in conf/distro/include (edge-cve-ignores.inc).")
    for recipe in sorted(by_recipe):
        print("\n# --- pn-%s ---" % recipe)
        for issue in sorted(by_recipe[recipe], key=score_of, reverse=True):
            hint = (issue.get("description") or
                    issue.get("detail", "")).replace('"', "'")[:70]
            print('CVE_STATUS[%s] = "<reason>"   # %.1f %s' %
                  (issue["id"], score_of(issue), hint))


def worklist(rows, kernel_names, args):
    """Rank distinct IDs without discarding evidence from other recipes."""
    groups = {}
    for pkg, issue in rows:
        if args.kernel or pkg["name"] not in kernel_names:
            groups.setdefault(issue["id"], []).append((pkg, issue))
    ranked = sorted(groups.items(), key=lambda item: (
        -max(score_of(issue) for _, issue in item[1]), item[0]))
    print(f"\n=== {len(groups)} distinct CVEs in the selected listing ===")
    if not args.all:
        ranked = ranked[:args.top]
    for cve, matches in ranked:
        _, lead = max(matches, key=lambda row: score_of(row[1]))
        print(f"\n{score_of(lead):4.1f}  {cve}  {lead.get('summary', '')}")
        for pkg, issue in matches:
            print("  %s %s [%s] %s" % (pkg["name"], pkg.get("version", ""),
                  issue.get("status", ""), issue.get("description") or issue.get("detail", "")))
        print(" ", lead.get("vectorString", ""), lead.get("link", ""))


def report(args):
    path = select_report(args)
    data = load(path)
    kernel_names = report_kernel_recipes(data)
    build_year = args.year or datetime.date.today().year

    print("# report: %s" % path.name)

    status_totals = {}
    for pkg, issue in cve_iter(data, "*"):
        status = issue.get("status", "?")
        status_totals[status] = status_totals.get(status, 0) + 1
    print("# status totals: " +
          ", ".join("%s=%d" % (k, status_totals[k])
                    for k in sorted(status_totals)))

    rows = list(cve_iter(data, args.status))
    if not rows:
        print("# no issues with status=%s" % args.status)
        return

    # Severity buckets + kernel split.
    buckets = {label: 0 for label, _ in BUCKETS}
    kernel = nonkernel = 0
    for pkg, issue in rows:
        buckets[bucket_of(score_of(issue))] += 1
        if pkg["name"] in kernel_names:
            kernel += 1
        else:
            nonkernel += 1

    print("\n=== %s CVSS distribution (CISA buckets) ===" % args.status)
    for label, _ in BUCKETS:
        print("  %-20s %4d" % (label, buckets[label]))
    print("  %-20s %4d" % ("TOTAL", len(rows)))
    print("\n=== kernel split ===")
    print("  %-20s %4d  (%s)" % ("kernel", kernel, ", ".join(sorted(kernel_names)) or "none identified"))
    print("  %-20s %4d" % ("userland/other", nonkernel))

    if args.csv:
        write_cve_csv(args.csv, rows)
        print("\n# wrote %d rows to %s" % (len(rows), args.csv))

    if args.group:
        worklist(rows, kernel_names, args)
        return

    if args.cve_status:
        emit_cve_status(rows, args.status)
        return

    # Sorted non-kernel table (kernel needs config-aware triage, not a list).
    listed = sorted(
        ((pkg, issue) for pkg, issue in rows if pkg["name"] not in kernel_names),
        key=lambda pi: score_of(pi[1]), reverse=True,
    )
    if args.kernel:
        listed = sorted(rows, key=lambda pi: score_of(pi[1]), reverse=True)
    limit = len(listed) if args.all else min(args.top, len(listed))

    print("\n=== top %d %s by CVSS%s ===" %
          (limit, args.status, "" if args.kernel else " (excl. kernel)"))
    print("  %-6s %-18s %-24s %-16s %s" %
          ("SCORE", "CVE", "PACKAGE", "MATCH", "NOTE"))
    for pkg, issue in listed[:limit]:
        note = issue.get("description") or issue.get("summary", "")
        flag = ""
        if cve_year(issue["id"]) > build_year:
            flag = "[future-dated] "
        elif "fixed" in note.lower():
            flag = "[fixed?] "
        print("  %-6.1f %-18s %-24s %-16s %s%s" % (
            score_of(issue), issue["id"], pkg["name"][:24],
            issue.get("detail", "")[:16], flag, note[:60]))

    if not args.kernel and kernel:
        print("\n# %d kernel CVEs hidden; --kernel to include, "
              "--all to list every row" % kernel)


# License classification works on the SPDX expression string only, so it is
# format-independent (SPDX 2.2 or 3.0.1). Risk is tuned for an embedded image:
# v3 / AGPL anti-tivoization + network clauses are HIGH; v2 copyleft (GPL-2.0,
# the kernel license, ubiquitous) is the informational copyleft-weak tier,
# not HIGH.
STRONG_COPYLEFT = ("AGPL-3.0", "GPL-3.0", "LGPL-3.0", "AGPL", "EUPL")
WEAK_COPYLEFT = ("GPL-2.0", "GPL-1.0", "LGPL-2", "MPL", "EPL", "CDDL",
                 "CPL", "OSL", "GPL", "LGPL")
PERMISSIVE = ("MIT", "BSD", "APACHE", "ISC", "ZLIB", "LIBPNG", "AFL",
              "ARTISTIC", "BSL", "NCSA", "X11", "BOOST", "CURL", "FTL",
              "OPENSSL", "PSF", "UNICODE")
PUBLIC_DOMAIN = ("CC0", "PUBLICDOMAIN", "PUBLIC-DOMAIN", "UNLICENSE", "0BSD")
PROPRIETARY = ("PROPRIETARY", "COMMERCIAL", "LICENSEREF-PROPRIETARY")

_LIC_OPS = ("AND", "OR", "WITH", "(", ")")


def license_tokens(expr):
    """Individual license identifiers in an SPDX expression (no operators)."""
    parts = re.split(r"(\s+AND\s+|\s+OR\s+|\s+WITH\s+|\(|\))", expr or "")
    out = []
    for part in parts:
        part = part.strip()
        if part and part not in _LIC_OPS:
            out.append(part)
    return out


def classify_license(expr):
    """Return (category, risk) for an SPDX license expression.

    category: proprietary | copyleft-strong | copyleft-weak | permissive |
              public_domain | custom | unknown
    risk    : HIGH | MEDIUM | LOW
    """
    if not expr or expr.upper() in ("NOASSERTION", "NONE", ""):
        return "unknown", "MEDIUM"
    upper = expr.upper()
    if any(m in upper for m in PROPRIETARY):
        return "proprietary", "HIGH"
    tokens = [t.upper() for t in license_tokens(expr)] or [upper]
    if any(any(s in t for s in (m.upper() for m in STRONG_COPYLEFT))
           for t in tokens):
        return "copyleft-strong", "HIGH"
    if any(any(w in t for w in (m.upper() for m in WEAK_COPYLEFT))
           for t in tokens):
        return "copyleft-weak", "MEDIUM"
    if any(any(p in t for p in PERMISSIVE) for t in tokens):
        return "permissive", "LOW"
    if any(any(d in t for d in PUBLIC_DOMAIN) for t in tokens):
        return "public_domain", "LOW"
    if "LICENSEREF-" in upper:
        return "custom", "MEDIUM"
    return "unknown", "MEDIUM"


def recipe_key(spdx_id):
    """The per-recipe document segment after /spdxdocs/ — the node join key.

    A recipe's package, source, file and license nodes all share this
    segment but differ in the content-hash segment that follows it, so
    relationships whose 'from' is a source/file node still map back to the
    recipe package by this key.
    """
    if not spdx_id or "/spdxdocs/" not in spdx_id:
        return None
    return spdx_id.split("/spdxdocs/", 1)[1].split("/", 1)[0]


def write_sbom_csv(path, packages, licenses_by_recipe):
    with open(path, "w", newline="") as f:
        w = csv.writer(f)
        w.writerow(["package", "version", "license", "category", "risk",
                    "downloadLocation", "packageUrl", "homePage"])
        for pkg in packages:
            key = recipe_key(pkg.get("spdxId", ""))
            exprs = sorted(licenses_by_recipe.get(key, set()))
            licenses = " | ".join(exprs) or "NOASSERTION"
            category, risk = classify_license(exprs[0] if exprs else "")
            w.writerow([
                pkg.get("name", ""), pkg.get("software_packageVersion", ""),
                licenses, category, risk,
                pkg.get("software_downloadLocation", ""),
                pkg.get("software_packageUrl", ""),
                pkg.get("software_homePage", ""),
            ])


def sbom(args):
    path = select_report(args, SPDX_SUFFIX)
    print("# loading %s (large graph; a moment) ..." % path.name,
          file=sys.stderr)
    graph = load(path).get("@graph", [])

    packages = [n for n in graph if n.get("type") == "software_Package"]
    license_expr = {
        node["spdxId"]: node.get("simplelicensing_licenseExpression", "")
        for node in graph
        if node.get("type") == "simplelicensing_LicenseExpression"
    }

    # recipe-key -> set(license expression strings), via hasDeclaredLicense.
    licenses_by_recipe = {}
    for node in graph:
        if (node.get("type") == "Relationship" and
                node.get("relationshipType") == "hasDeclaredLicense"):
            key = recipe_key(node.get("from", ""))
            if key is None:
                continue
            for target in node.get("to", []):
                expr = license_expr.get(target)
                if expr:
                    licenses_by_recipe.setdefault(key, set()).add(expr)

    # SPDX 3.0 splits package nodes by software_primaryPurpose: 'source' nodes
    # are the fetched upstream artifacts (they carry the download URL); 'install'
    # / 'specification' nodes are the locally-built packages and recipes (which
    # correctly have no download URL). A download-coverage gap is only meaningful
    # over 'source' nodes.
    license_counts = {}
    no_license = []
    source_no_url = []
    purpose = {}
    for pkg in packages:
        p = pkg.get("software_primaryPurpose", "unknown")
        purpose[p] = purpose.get(p, 0) + 1
        key = recipe_key(pkg.get("spdxId", ""))
        licenses = licenses_by_recipe.get(key, set())
        if licenses:
            for expr in licenses:
                license_counts[expr] = license_counts.get(expr, 0) + 1
        elif p != "source":
            no_license.append(pkg.get("name", "?"))
        if p == "source" and not pkg.get("software_downloadLocation"):
            source_no_url.append(pkg.get("name", "?"))

    # Per-package category tally (each package counted once by its license).
    packages_by_category = {}
    for pkg in packages:
        # Match the CSV's first sorted expression for multi-license recipes.
        expr = min(licenses_by_recipe.get(recipe_key(pkg.get("spdxId", "")), ()), default="")
        category, _ = classify_license(expr)
        packages_by_category[category] = packages_by_category.get(category, 0) + 1

    print("# sbom: %s" % path.name)
    print("\n=== inventory ===")
    print("  recipes                  %5d" % purpose.get("specification", 0))
    print("  installed packages       %5d" % purpose.get("install", 0))
    print("  source artifacts         %5d  (fetched upstream sources)"
          % purpose.get("source", 0))
    print("  distinct licenses        %5d" % len(license_counts))
    print("  packages w/o license     %5d  (built packages only; source excluded)"
          % len(no_license))
    print("  source artifacts w/o URL %5d  (download-location coverage gap)"
          % len(source_no_url))

    print("\n=== license categories (by package) ===")
    for category in ("proprietary", "copyleft-strong", "copyleft-weak",
                     "permissive", "public_domain", "custom", "unknown"):
        if packages_by_category.get(category):
            print("  %-16s %5d" % (category, packages_by_category[category]))

    limit = len(license_counts) if args.all else min(args.top, len(license_counts))
    print("\n=== top %d license expressions ===" % limit)
    for expr, count in sorted(license_counts.items(),
                              key=lambda kv: (-kv[1], kv[0]))[:limit]:
        category, risk = classify_license(expr)
        mark = "  <<< %s" % category if risk == "HIGH" else ""
        print("  %4d  %s%s" % (count, expr, mark))

    review = sorted(e for e in license_counts
                    if classify_license(e)[1] == "HIGH")
    if review:
        print("\n=== HIGH-risk license expressions (embedded review) ===")
        print("# copyleft-strong = v3 / AGPL anti-tivoization + network "
              "clauses; proprietary = verify distribution rights.")
        for expr in review:
            print("  %-16s %s" % (classify_license(expr)[0], expr))

    if args.csv:
        write_sbom_csv(args.csv, packages, licenses_by_recipe)
        print("\n# wrote %d package rows to %s" % (len(packages), args.csv))
