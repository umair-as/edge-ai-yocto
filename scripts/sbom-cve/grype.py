# SPDX-License-Identifier: MIT
"""Compare an optional Grype scan against Yocto recipe and CVE pairs."""

import csv
import os
import re

from reports import (
    REPORT_SUFFIX, die, load, report_kernel_recipes, select_report,
)

# Grype severity -> print order.
SEV_ORDER = ["Critical", "High", "Medium", "Low", "Negligible", "Unknown"]

CVE_RE = re.compile(r"^CVE-\d{4}-\d+$", re.I)
# Strip trailing -<version>-<release>.src.rpm from a sourceRpm string.
SRPM_RE = re.compile(r"^(.+?)-[^-]+-[^-]+\.src\.rpm$")


# --------------------------------------------------------------------------
# sbom-cve-check index
# --------------------------------------------------------------------------

def build_yocto_index(data):
    """Return (known_pairs, known_recipes) from the cve-check yocto.json.

    known_pairs   : set of (recipe_name, CVE_ID_UPPER) across ALL statuses --
                    if sbom-cve-check evaluated it under any status it was not
                    "missed".
    known_recipes : set of recipe names sbom-cve-check knows (the identity
                    universe).
    """
    if data.get("version") != "1":
        die("unexpected cve-check format version: %r" % data.get("version"))
    known_pairs, known_recipes = set(), set()
    for pkg in data.get("package", []):
        name = pkg.get("name", "")
        known_recipes.add(name)
        for issue in pkg.get("issue", []):
            cve_id = (issue.get("id") or "").upper()
            if cve_id:
                known_pairs.add((name, cve_id))
    return known_pairs, known_recipes


# --------------------------------------------------------------------------
# Grype match -> candidate recipe names + CVE set
# --------------------------------------------------------------------------

def candidate_recipes(artifact):
    """Recipe-name candidates for a Grype artifact, best-effort, ordered.

    RPM: source package (upstreams[].name, then sourceRpm) is the Yocto PN.
    Python: the dist name and its python3-<name> recipe form.
    Go module: the Go std library maps to the go-runtime recipe; a module
      path maps to its trailing path segments (github.com/org/proj ->
      proj, org). Most vendored Go deps have no dedicated recipe, so they
      stay irreconcilable -- that is the intended signal, not a failure.
    Everything else: the artifact name.
    """
    candidates = []
    for upstream in artifact.get("upstreams", []) or []:
        name = upstream.get("name")
        if name:
            candidates.append(name)
    metadata = artifact.get("metadata") or {}
    source_rpm = metadata.get("sourceRpm") or ""
    srpm_match = SRPM_RE.match(source_rpm)
    if srpm_match:
        candidates.append(srpm_match.group(1))
    name = artifact.get("name", "")
    pkg_type, language = artifact.get("type", ""), artifact.get("language", "")
    if pkg_type == "go-module" or language == "go":
        if name == "stdlib":
            candidates += ["go-runtime", "go"]
        else:
            segments = [s for s in name.split("/") if s and s != "..."]
            # trailing two path segments, proj before org
            candidates += list(reversed(segments[-2:]))
    elif name:
        candidates.append(name)
        if pkg_type == "python" or language == "python":
            candidates.append("python3-" + name)
    # de-dup, preserve order
    seen, ordered = set(), []
    for candidate in candidates:
        if candidate and candidate not in seen:
            seen.add(candidate)
            ordered.append(candidate)
    return ordered


def cve_ids(match):
    """All CVE ids on a match: the primary id plus related aliases."""
    ids = set()
    vuln_id = (match.get("vulnerability", {}).get("id") or "")
    if CVE_RE.match(vuln_id):
        ids.add(vuln_id.upper())
    for related in match.get("relatedVulnerabilities", []) or []:
        related_id = related.get("id") or ""
        if CVE_RE.match(related_id):
            ids.add(related_id.upper())
    return ids


def severity_of(match):
    sev = (match.get("vulnerability", {}).get("severity") or "Unknown").title()
    return sev if sev in SEV_ORDER else "Unknown"


# --------------------------------------------------------------------------
# reconcile
# --------------------------------------------------------------------------

def reconcile(grype, known_pairs, known_recipes):
    """Classify each Grype (recipe-resolved) CVE finding.

    Returns a dict of bucket -> list of record dicts. A single Grype match
    can contribute several CVEs; each (resolved_recipe, CVE) is one record.
    De-duplicated on (bucket-key) so the same pair from two install-package
    artifacts of one recipe is counted once.
    """
    buckets = {"overlap": {}, "new": {}, "irreconcilable": {}, "non_cve": {}}
    for match in grype.get("matches", []):
        artifact = match.get("artifact", {})
        candidates = candidate_recipes(artifact)
        matched_recipe = next((c for c in candidates if c in known_recipes), None)
        severity = severity_of(match)
        cve_set = cve_ids(match)
        base_record = {
            "artifact": artifact.get("name", ""),
            "artifact_version": artifact.get("version", ""),
            "type": artifact.get("type", ""),
            "resolved_recipe": matched_recipe or (candidates[0] if candidates else ""),
            "candidates": "|".join(candidates),
            "severity": severity,
            "fix_state": (match.get("vulnerability", {}).get("fix", {})
                          or {}).get("state", ""),
        }
        if not cve_set:
            # GHSA/other only -- no CVE identity to reconcile on.
            ghsa_id = match.get("vulnerability", {}).get("id", "")
            buckets["non_cve"].setdefault((base_record["artifact"], ghsa_id),
                                          dict(base_record, cve=ghsa_id))
            continue
        for cve in cve_set:
            record = dict(base_record, cve=cve)
            if matched_recipe is None:
                buckets["irreconcilable"].setdefault(
                    (base_record["candidates"], cve), record)
            elif (matched_recipe, cve) in known_pairs:
                buckets["overlap"].setdefault((matched_recipe, cve), record)
            else:
                buckets["new"].setdefault((matched_recipe, cve), record)
    return {k: list(v.values()) for k, v in buckets.items()}


def sev_table(records, kernel_names):
    counts = {s: {"kernel": 0, "userland": 0} for s in SEV_ORDER}
    for record in records:
        side = "kernel" if record["resolved_recipe"] in kernel_names else "userland"
        counts[record["severity"]][side] += 1
    return counts


def descriptor_provenance(grype, grype_path):
    """Grype + DB version. grype dir: leaves descriptor.db null, so fall back
    to the sidecar grype-db-status.json / grype-version.json written next to
    the scan by install-scanners.sh / the scan driver."""
    descriptor = grype.get("descriptor", {}) or {}
    db_info = (descriptor.get("db") or {})
    prov = {
        "grype": descriptor.get("version") or "?",
        "db_schema": db_info.get("schemaVersion") or db_info.get("schema") or "?",
        "db_built": db_info.get("built") or "?",
    }
    sidecar = os.path.join(os.path.dirname(grype_path) or ".",
                           "grype-db-status.json")
    if "?" in (prov["db_schema"], prov["db_built"]) and os.path.exists(sidecar):
        status = load(sidecar)
        prov["db_schema"] = status.get("schemaVersion", prov["db_schema"])
        prov["db_built"] = status.get("built", prov["db_built"])
    if prov["grype"] == "?":
        version_sidecar = os.path.join(os.path.dirname(grype_path) or ".",
                                       "grype-version.json")
        if os.path.exists(version_sidecar):
            prov["grype"] = load(version_sidecar).get("version", "?")
    return prov


def reconcile_report(args):

    yocto_path = select_report(args)
    grype_path = args.grype
    if not grype_path:
        if not yocto_path.name.endswith(REPORT_SUFFIX):
            die("pass --grype for a Yocto report with a nonstandard filename")
        stem = yocto_path.name.removesuffix(REPORT_SUFFIX)
        grype_path = yocto_path.with_name(stem + ".grype.json")
        if not grype_path.is_file():
            die(f"no matching scan at {grype_path}. Pass --grype for this image.")
    grype = load(grype_path)
    yocto_data = load(yocto_path)
    known_pairs, known_recipes = build_yocto_index(yocto_data)
    known_cves = {cve for _, cve in known_pairs}
    prov = descriptor_provenance(grype, grype_path)

    buckets = reconcile(grype, known_pairs, known_recipes)
    new, overlap = buckets["new"], buckets["overlap"]
    irreconcilable, non_cve = buckets["irreconcilable"], buckets["non_cve"]

    print("# grype  : %s" % os.path.basename(grype_path))
    print("# yocto  : %s" % os.path.basename(yocto_path))
    print("# grype %s | DB schema %s built %s" %
          (prov["grype"], prov["db_schema"], prov["db_built"]))
    print("# sbom-cve-check: %d recipes, %d (recipe,CVE) pairs" %
          (len(known_recipes), len(known_pairs)))
    print("# grype matches: %d" % len(grype.get("matches", [])))

    print("\n=== reconciliation (by recipe+CVE identity) ===")
    print("  %-26s %5d   (Grype agrees with sbom-cve-check)" %
          ("overlap", len(overlap)))
    print("  %-26s %5d   <== NEW: missed on a tracked recipe" % ("new", len(new)))
    print("  %-26s %5d   (identity unresolved -- reported separately)" %
          ("irreconcilable-identity", len(irreconcilable)))
    print("  %-26s %5d   (GHSA/other, no CVE -- reported separately)" %
          ("non-cve findings", len(non_cve)))

    print("\n=== NEW findings by severity (kernel / userland) ===")
    sev_counts = sev_table(new, report_kernel_recipes(yocto_data))
    print("  %-12s %8s %10s %8s" % ("SEVERITY", "kernel", "userland", "total"))
    total_kernel = total_userland = 0
    for severity in SEV_ORDER:
        k = sev_counts[severity]["kernel"]
        u = sev_counts[severity]["userland"]
        if k or u:
            print("  %-12s %8d %10d %8d" % (severity, k, u, k + u))
        total_kernel += k
        total_userland += u
    print("  %-12s %8d %10d %8d" %
          ("TOTAL", total_kernel, total_userland, total_kernel + total_userland))

    def listing(title, records, limit):
        records = sorted(records, key=lambda r: (SEV_ORDER.index(r["severity"]),
                                                 r["resolved_recipe"]))
        print("\n=== %s (top %d of %d) ===" %
              (title, min(limit, len(records)), len(records)))
        print("  %-10s %-18s %-22s %-9s %s" %
              ("SEVERITY", "CVE", "RECIPE", "TYPE", "INSTALLED-PKG"))
        for record in records[:limit]:
            print("  %-10s %-18s %-22s %-9s %s" %
                  (record["severity"], record["cve"], record["resolved_recipe"][:22],
                   record["type"], record["artifact"]))

    # Global CVE-id lens: independent of package mapping, is the CVE itself
    # anywhere in sbom-cve-check? Separates "missed under a tracked recipe"
    # and "identity-unresolved" into CVEs sbom-cve-check is wholly blind to
    # vs. CVEs it already carries elsewhere.
    grype_cve_ids = {r["cve"] for r in new + overlap + irreconcilable}
    blind = sorted(c for c in grype_cve_ids if c not in known_cves)
    print("\n=== global CVE-id lens (ignores package identity) ===")
    print("  distinct CVE ids from Grype          %5d" % len(grype_cve_ids))
    print("  of those, present in sbom-cve-check  %5d" %
          len(grype_cve_ids & known_cves))
    print("  of those, ABSENT from sbom-cve-check %5d  <== true blind spot" %
          len(blind))

    listing("NEW (missed by sbom-cve-check, identity-reconciled)", new, args.top)
    listing("IRRECONCILABLE-IDENTITY (NOT counted as new)", irreconcilable,
            min(args.top, 25))

    if args.new_csv:
        write_csv(args.new_csv, new)
        print("\n# wrote %d NEW rows to %s" % (len(new), args.new_csv))
    if args.irrecon_csv:
        write_csv(args.irrecon_csv, irreconcilable)
        print("# wrote %d irreconcilable rows to %s" %
              (len(irreconcilable), args.irrecon_csv))


def write_csv(path, records):
    cols = ["severity", "cve", "resolved_recipe", "type", "artifact",
            "artifact_version", "fix_state", "candidates"]
    with open(path, "w", newline="") as f:
        w = csv.writer(f)
        w.writerow(cols)
        for record in sorted(records, key=lambda r: (SEV_ORDER.index(r["severity"]),
                                                     r["resolved_recipe"])):
            w.writerow([record.get(c, "") for c in cols])
