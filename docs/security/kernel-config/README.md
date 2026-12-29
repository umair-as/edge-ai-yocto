# Kernel hardening evidence

Per board, the expanded kernel `.config` the **prod** build produces, checked
against the [KSPP](https://kspp.github.io/) recommendations with
[kernel-hardening-checker](https://github.com/a13xp0p0v/kernel-hardening-checker).
The failures this platform accepts, each with its reason, are the board's
baseline in the BSP layer. Together they make the hardened-kernel claim
checkable from the repository alone.

| File | Content | Produced by |
|---|---|---|
| `<board>-prod.config` (here) | `${B}/.config` after `bitbake virtual/kernel -c configure` at `EDGE_PROFILE=prod` | `make kernel-config-export BOARD=<board>`, then copied here |
| `meta-edge-bsp/recipes-kernel/linux/files/khc/<board>-prod.baseline.json` | `accepted_failures`: option → reason; `tool_version` of the checker | `khc-gate.py --update`, reasons filled in by hand |
| `meta-edge-bsp/recipes-kernel/linux/files/khc/khc-gate.py` | the gate: fails on a failure outside the baseline, on a reason that is not a non-empty string, and on a checker version other than the recorded one | — |

The prod tier is the one under claim: the dev tier adds debug fragments
(`EDGE_KERNEL_DEV_FRAGMENTS`) and is not what ships.

## Where the gate runs

- **Every prod kernel build.** `do_edge_khc_gate` (`edge-kernel-policy.inc`,
  both kernel providers) runs the gate from `kernel-hardening-checker-native`
  on the resolved `.config` after `do_configure` and before `do_compile`. A
  failure stops the build. The gate script and the baseline enter the task
  signature by checksum, so a change to either re-runs the gate and the
  compile after it; an old stamp or sstate object cannot hide a policy change.
  The checker version is pinned in the distro
  (`PREFERRED_VERSION_kernel-hardening-checker-native`) to the version the
  baselines record. Dev kernels are not gated. The mandatory symbols a prod
  kernel must carry (module signature enforcement, dm-verity, the LSM stack)
  are asserted independently by `do_edge_kernel_policy_assert`; a baseline
  entry cannot waive them.
- **On demand** (`make kernel-hardening-check BOARD=<board>`): re-derives
  the prod `.config` on the build host and runs the gate on it. Comparing that
  export with the snapshot here shows whether the snapshot is stale. Snapshot
  freshness and hardening policy are different checks: an unrelated config
  change stales the snapshot without violating policy.

## Refreshing after a kernel config change

```bash
make kernel-config-export BOARD=rzv2l
cp build/khc/rzv2l-prod.config docs/security/kernel-config/
meta-edge-bsp/recipes-kernel/linux/files/khc/khc-gate.py \
    --config docs/security/kernel-config/rzv2l-prod.config \
    --baseline meta-edge-bsp/recipes-kernel/linux/files/khc/rzv2l-prod.baseline.json --update
# fill in the reason of every new entry, drop entries reported as now passing
```

The checker needs the expanded `.config`; a `.cfg` fragment or a defconfig
carries no architecture or version and no materialised defaults. The on-device
run (`kernel-hardening-checker -a`, adding `/proc/cmdline` and sysctl) is the
release-checklist counterpart of this directory.

### VENTUNO Q

The VENTUNO Q files are configuration evidence, not evidence of a prod image.
Nothing in its boot chain verifies the UKI, so the image class refuses a prod
image for this board, and the export stops at the same check
([ADR-0016](../../adr/0016-ventuno-q-uefi-uki-boot-chain.md)). The snapshot was
exported with `EDGE_ALLOW_UNANCHORED_VERITY = "1"` set for that one run through
`bitbake -R`. No tracked file sets it.

Its kernel also keeps `KPROBES` and `FUNCTION_TRACER`, which `meta-qcom`
enables in `qcom.config`. The other boards' prod kernels have both off.

## What the baseline is and is not

The baseline exempts an option by name. It records that the option fails and
why, not the value it fails with, so a further weakening of an exempt option
passes the gate; the snapshot diff shows such a change, and refreshing the
snapshot clears it. Snapshots, checker 0.6.17.1, 229 checks each:

| Board | Kernel | Snapshot | Accepted failures |
|---|---|---|---|
| `rzv2l` | 6.12.59-cip14 | 2026-12-28 | 49 |
| `raspberrypi5` | 6.18.70 | 2026-12-28 | 52 |
| `ventuno-q` | 6.18.63 | 2026-12-28 | 51 |

The accepted-failure counts are the size of the exemption
list, not a vulnerability count and not a certification: entries are
recommendations that do not apply to this hardware, that conflict with required
functionality, or that are open hardening work, and each reason says which.
