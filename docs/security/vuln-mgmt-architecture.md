# Vulnerability management architecture

Use [CVE triage](cve-triage.md) to investigate one image and
[Vulnerability handling](vuln-handling.md) to assess a release. The
[security baseline](security-baseline.md#vulnerability-handling-process)
describes the scope of the controls.

## Pipeline

![Each image produces a Yocto CVE report and SPDX inventory. An optional Grype scan of the same rootfs adds a second view. Archived releases can be rescanned without a build.](diagrams/vuln-mgmt-pipeline.svg)

The distro enables `create-spdx` and `sbom-cve-check` in
[`edge-floor.inc`](../../meta-edge-distro/conf/distro/include/edge-floor.inc).
[`edge-cve-db.inc`](../../meta-edge-distro/conf/distro/include/edge-cve-db.inc)
pins the build's NVD and CVE List revisions. All three boards use this path.

Run `make cve` to list the host commands in
[`scripts/sbom-cve`](../../scripts/sbom-cve/__main__.py). The report readers
use existing artifacts. Specify both board and tier for the latest dated
output, or pass `-i FILE` alone to examine an exact report. An ambiguous
selection fails.

```bash
make cve ARGS='report --board ventuno-q --image dev --group --all'
make cve ARGS='sbom --board rzv2l --image prod'
make cve ARGS='kernel --board raspberrypi5 sources'
```

| Command | Input and interpretation |
|---|---|
| `report` | Reads package and issue rows in `*.sbom-cve-check.yocto.json`. The default listing shows Unpatched userland findings. Use `--kernel` to include kernel recipes. |
| `sbom` | Reads `*.sbom-cve-check.spdx.json` for the [package and license inventory](cve-triage.md#sbom-inventory-and-licenses). |
| `kernel` | `sources` checks the retained kernel and module source inventory against the build. `normalize` writes a report copy for upstream version analysis. `compare` includes added and removed IDs. |
| `reconcile` | Compares the Yocto report with Grype JSON from the **same rootfs**. Supply the scan with `--grype FILE`. |

### Monitoring an archived release

The [monitor](../../scripts/sbom-cve/monitor.py) writes evidence outside
the checkout. It runs a separately installed `sbom-cve-check` without BitBake.
Use each command's `--help` for the required arguments.

1. Use `refresh` to seal the advisory revisions used for the release.
2. Use `archive` to retain the image SPDX document, enriched SPDX, manifest,
   CVE report, test data and package map for one build stamp.
3. Run `calibrate` with the release snapshot. Require a byte-identical CVE
   report before interpreting changes.
4. Use `refresh` to seal new advisory revisions, then `monitor` to rescan
   the archived image SBOM and compare against the release. Review the
   userland worklist and the kernel findings separately.
5. Check exploitation signals for **all** open findings, including those
   whose status stayed the same. This is a separate manual review.

## Decisions

| Decision | Consequence for review |
|---|---|
| D1. Group userland findings by CVE | `report --group` ranks distinct IDs. Check each matching recipe and version before deciding applicability. |
| D2. Keep dispositions in version control | Review recipe `CVE_STATUS` changes alongside shipped code. A shared product identity can produce multiple package rows for one decision. |
| D3. Preserve the meaning of each disposition | Separate a fix or absence of vulnerable code from mitigation, temporary lack of reachability and risk acceptance. The latter remain open. |
| D4. Require independent human review | Treat generated scaffolds and automated backport suggestions as proposals. Verify every claim against the upstream advisory or fix and the shipped source, binary and configuration. |
| D5. Look beyond recipe matches | Use an independent rootfs scan to investigate bundled dependencies such as Go modules inside container tools. |
| D6. Review kernels separately | Check source coverage, the board's resolved configuration and vendor changes. Follow [kernel CVE triage](kernel-cve-triage.md) before recording exclusions. |
| D7. Separate reproduction from verification | Pin scanner and feed revisions to reproduce a result. Verify the disposition from primary sources. Hold feeds constant when comparing a change to the image. |

### The CVE_STATUS propagation gap

The oe-core `SPDX_INCLUDE_VEX = "current"` setting omits already-fixed
entries. If the advisory database still matches a shipped version, a rescan
can therefore flag an issue that the recipe correctly marks fixed.

![Under current, the exported SPDX document can omit a fixed-version assertion before the report is regenerated.](diagrams/cve-status-propagation-gap.svg)

The distro selects `SPDX_INCLUDE_VEX = "all"` so exportable decisions
survive the scan. `unknown` is skipped. Read the
[SPDX VEX relationships](vex-and-cve-status.md) for the asserted meaning.
The flat report alone cannot establish that an inherited assertion is valid.

### Coverage limits

- **Grype coverage (OQ-2).** Verify which matchers ran. Distro detection
  can leave only language packages covered. Reconciliation checks candidate
  recipe and CVE pairs across all Yocto statuses. An overlap means the pair
  was evaluated. A new pair, an unresolved recipe and a finding without a
  CVE ID are separate review cases.
- **Kernel coverage (OQ-5).** Source coverage checks cannot determine the
  applicability of every vendor patch or out-of-tree driver. See [moving the
  kernel version](kernel-cve-triage.md#moving-the-kernel-version).
- **Inherited decisions (OQ-8).** An upstream Ignored entry can become a
  public `doesNotAffect` assertion. Review the evidence before adopting it
  as a product decision. An upstream refusal to fix applicable code cannot
  establish that the product is unaffected.
