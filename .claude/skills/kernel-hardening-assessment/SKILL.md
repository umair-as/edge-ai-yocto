---
name: kernel-hardening-assessment
description: "Assess an effective or running Yocto kernel configuration, interpret kernel-hardening-checker findings, or trace a hardening fragment that failed to take effect. Use for scoped hardening review and remediation proposals. Routine recipe work and CVE triage have their own workflows."
---

# Kernel hardening assessment

## Establish which kernel the evidence describes

Record the board, provider, kernel version and revision, tier, active flags and
source revision. Select the evidence appropriate to the claim:

| Evidence | Where to look |
|---|---|
| Requested settings | Provider defconfig, machine overrides and ordered fragments. Start with `edge-kernel-policy.inc`, the provider recipe or append, and the active distro profile. |
| Effective build config | The matching provider's `${B}/.config` after `do_configure`. Use a provenance-matched artifact if available. `make kernel-config-export BOARD=<board>` configures only and defaults to prod. |
| Running kernel config | On an authorized target, match the board, image/slot and kernel identity. Use `/proc/config.gz` when available or a config extracted from the identified booted kernel artifact. Record missing evidence explicitly. |
| Runtime state | Observe `/proc/cmdline`, relevant effective sysctls and the control itself, such as SELinux mode, lockdown state or the verity root mapping. Use the existing target checks for the claim. |

A saved prod snapshot supports historical or offline analysis. Verify its
identity before claiming it represents current inputs. Use the intended
composition if regenerating an export, coordinate shared build access, and
follow the `prebuild-gate` and worktree guidance for authorized build tasks.

For a fragment discrepancy, check that the active provider actually consumes
it. Trace effective `SRC_URI`, fragment order and later overrides, then inspect
the provider's Kconfig symbol, dependencies, selections and toolchain guards.
Use `kernel_configcheck` when the provider exposes it, and compare the requested
value to the post-configure result. Record the cause or the evidence still
needed. [Yocto kernel development manual](https://docs.yoctoproject.org/6.0/kernel-dev/common.html)

## Interpret and report

1. Use the checker version pinned by the distro. For an existing expanded
   config, follow the [kernel evidence guide](../../../docs/security/kernel-config/README.md)
   and run the existing `khc-gate.py --config <config> --baseline <baseline>`
   with the matching baseline. `make kernel-hardening-check BOARD=<board>`
   performs a new export and a host gate. Check for the tool on PATH and the
   configured module key before choosing this path. For a board without a
   baseline, report checker findings with explicit config input and mark KHC
   baseline coverage unavailable. Checker auto mode (`-a`) measures its
   local running host or target. Keep partial observations explicit.
2. Read the actual independent mandatory-symbol assertion and any
   board-specific additions in the provider metadata. Configure-only
   export does not execute that assertion or the in-build KHC task.
   Compare each relevant checker finding's observed and recommended values,
   applicability and baseline reason. The gate accepts by finding name.
   Read the effective config and raw checker output (`-c <config> -m json`)
   to compare values for accepted findings.
3. Adopt project requirements from the
   [security baseline](../../../docs/security/security-baseline.md) and
   active policy. Classify other findings as applicable improvements,
   hardware/provider-inapplicable, workload trade-offs or unresolved.
   Check upstream support and target constraints before proposing changes.
   For example, disabling user namespaces conflicts with rootless Podman.
   For lockdown, check the board's planned mode and activation path before
   proposing a change. The [FIT-board lockdown guidance](../../../docs/security/uboot-hardening.md)
   records that trade-off. Verify the active level on the identified boot.
4. Report board/tier, config digest and provenance, checker version, finding
   and evidence, disposition and reason, and the smallest proposed change
   with a relevant compatibility or runtime test. Account for memory, boot,
   performance and required modules or peripherals where the change affects
   them. Use `agent-evidence` for multi-phase work. Policy changes, baseline
   exceptions and hardware operations stay with the operator's authorization.

If a change is authorized, preserve the comparable before artifact, change one
logical group and verify the resolved delta and affected workload. Distinguish
compile-time, boot-time and runtime results. The checker gate covers its rule
set and baseline. Runtime enforcement requires evidence from the identified
boot. Use [the checker documentation](https://github.com/a13xp0p0v/kernel-hardening-checker)
for input modes and the board's existing boot and security checks for outcomes.

Sources include Michael Opdenacker's *Linux Kernel Hardening with the Yocto
Project* (Yocto Project Summit 2026.12, slides 5, 12–14, 18–19, 27 and 32) and
the [Linux kernel self-protection guide](https://docs.kernel.org/security/self-protection.html).
[Session and slides](https://pretalx.com/yocto-project-summit-2026-12/talk/LTSGFA/)
