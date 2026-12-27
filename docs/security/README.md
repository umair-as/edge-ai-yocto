# EDGE AI OS — Security Posture

EDGE AI OS applies an embedded Linux security baseline, extended to the edge AI surface (model delivery, accelerator isolation, inference containers), on real hardware: the Renesas RZ/V2L SMARC EVK (the first board, where every control below was first validated) and the Raspberry Pi 5 with the DEEPX DX-M1 accelerator (the second board, on a mainline kernel). Controls are distro-level unless a document says otherwise; the U-Boot hardening and OP-TEE documents are RZ/V2L-specific (the Pi runs oe-core U-Boot with its own Kconfig fragments and has no OP-TEE), and measurements quoted from a board are labelled with it. The design goals are:

- Every credential is **operator-supplied**, not committed.
- The normal boot path verifies a signed kernel, DTB, and root hash at U-Boot,
  with RAUC-managed A/B rollback. Neither chain is hardware-rooted or
  measured: on RZ/V2L, TF-A is built with `TRUSTED_BOARD_BOOT=0` and
  `MEASURED_BOOT=0`; on the Pi, the firmware loads U-Boot unauthenticated.
- The runtime is **CIS Level 1-aligned by default**, with additional hardening controls on the prod-tier roadmap.
- Every control is **documented and verifiable on-board**, with its status in one table.

Documents here:

- [`README.md`](README.md) — this orientation page.
- [`security-baseline.md`](security-baseline.md) — the security baseline:
  model delivery, accelerator isolation, the reach of a compromised inference
  container, and the per-control status of the platform.
- [`uboot-hardening.md`](uboot-hardening.md) — U-Boot surface-reduction
  architecture, feature tokens, and per-symbol rationale.
- [`selinux-101.md`](selinux-101.md) — SELinux mental model + the
  `meta-selinux` wiring on this distro.
- [`optee-userspace.md`](optee-userspace.md) — what the normal-world OP-TEE
  stack ships, the four selection toggles, and why the demo TAs are opt-in.
- [`cve-triage.md`](cve-triage.md) — reading the CVE report, the
  `CVE_STATUS` triage workflow (`python3 scripts/sbom-cve report`), and the
  disposition policy (vocabulary, target verification, invalidation
  triggers).
- [`VULN-HANDLING.md`](VULN-HANDLING.md) — how a finding is assessed (the
  reachability ladder), fixed, verified and recorded, and the release gate. The
  decisions behind it: [ADR-0013](../adr/0013-vulnerability-handling-cadence-and-release-gate.md).
- [`vex-and-cve-status.md`](vex-and-cve-status.md) — what each disposition
  asserts publicly: keyword → VEX mapping, why `SPDX_INCLUDE_VEX = "all"`,
  fix vs not-affected vs mitigation vs risk acceptance, and the
  coarse-justification caveat.
- [`kernel-config/`](kernel-config/README.md) — per-board prod kernel
  `.config` snapshot and the kernel-hardening-checker gate that every prod
  kernel build runs against the board's accepted-failure baseline.
- [`kernel-cve-triage.md`](kernel-cve-triage.md) — the config-reachability
  method for the kernel CVE line (OQ-5), its validation gate, and CIP-safety
  rules.
- [`kernel-cve-bump-cip14.md`](kernel-cve-bump-cip14.md) — the complementary
  lever: the HW-validated `linux-renesas` cip7 → cip14 version bump that clears
  **153 kernel CVEs** (net −148), its 4-tier capability gate, and the before/after
  comparison.
- [`sbom-analysis.md`](sbom-analysis.md) — reading the SPDX SBOM: package /
  license inventory and supply-chain gaps (`python3 scripts/sbom-cve sbom`).
- [`vuln-mgmt-architecture.md`](vuln-mgmt-architecture.md) — the
  vulnerability-management decisions, measured baseline, and open questions.
- [`vuln-tooling-survey.md`](vuln-tooling-survey.md) — the FOSS
  vuln-management tooling landscape and the SPDX 3.0.1 ingestion constraint that
  shapes the pipeline.

## What's enabled today (current image)

| Surface | Mechanism | Recipe / config |
|---|---|---|
| Boot integrity | U-Boot verifies image-specific signed FITs (`sha256,rsa4096:edge-fit-dev`) on both boards; TF-A authentication (RZ/V2L) remains off | `meta-edge-bsp/recipes-bsp/{trusted-firmware-a,u-boot,...}`, per-board U-Boot bbappends under `meta-edge-bsp/dynamic-layers/`, `meta-edge-distro/classes/edge-verity-image.bbclass` |
| Build-time userspace hardening | `security_flags.bbclass` (auto-inherit via `defaultsetup.conf`) — PIE / SSP-strong / FORTIFY_SOURCE / Wformat | distro-wide; verify `bitbake-getvar -r <recipe> SECURITY_CFLAGS` |
| Default credentials | `extrausers` with `EDGE_DEFAULT_PASSWORD_HASH` from operator's `kas/local.yml` (gitignored). Build fails noisily if unset. For the serial console and sudo only. | `meta-edge-distro/conf/distro/include/edge-users.inc`, `kas/local.yml.example` |
| Login policy | `root` shell allowed on physical serial only; SSH denies root, allows `devel` (in `wheel` group). SSH accepts keys only, the serial console asks for the password, on every image. | `edge-sshd-hardening` ships `sshd_config.d/99-edge-hardening.conf`; `edge-sudoers` ships `sudoers.d/10-edge-wheel` (password required, no NOPASSWD) |
| Kernel hardening | KASLR + kstack randomization, init-on-{alloc,free}, slab-freelist-{random,hardened}, hardened usercopy, stack-protector-strong, kexec off, /proc/kcore off, ldisc_autoload off, unpriv BPF off-default. LSM stack `lockdown,yama,landlock,selinux,bpf`. The prod `.config` is gated against a KSPP baseline in every prod kernel build (`do_edge_khc_gate`) | `meta-edge-bsp/recipes-kernel/linux/files/cfg/security-hardening.cfg`, applied to every kernel provider via `edge-kernel-policy.inc`; baselines in `files/khc/`; snapshot in [`kernel-config/`](kernel-config/README.md) |
| Kernel cmdline (boot args) | Signed slot DTB carries dm-verity geometry and hardening arguments | `meta-edge-distro/classes/edge-verity-image.bbclass` |
| Runtime rootfs integrity | Read-only ext4 with appended dm-verity tree; root hash authenticated by the slot FIT | `edge-verity-image.bbclass`, RAUC raw slots, `fitImage-A/B` |
| Sysctl drops | CIS L1 — dmesg/kptr restrict, unpriv BPF off (userns left enabled for rootless containers), ptrace_scope=1, protected_{symlinks,hardlinks,fifos,regular}, rp_filter, no ICMP redirects, no source route, no IP forward, SYN-cookies on, log_martians | `meta-edge-bsp/recipes-core/edge-sysctl-hardening/files/70-edge-hardening.conf` |
| Auditd ruleset | identity (passwd/group/shadow/sudoers), logins (wtmp/btmp/utmp/lastlog), sshd policy, kernel modules, time changes, network policy files, RAUC slot state, locked with `-e 2` | `meta-edge-bsp/recipes-security/edge-audit/files/10-edge.rules` |
| journald | persistent storage, bounded size (200M / 50M segments / 10 files), Forward{Syslog,KMsg,Wall}=no, rate-limited; integrity via `journalctl --verify` hash chain (FSS deprecated upstream) | `meta-edge-bsp/recipes-core/edge-journald-hardening/` |
| Sudo | Base: `%wheel ALL=(ALL:ALL) ALL`, password required. Dev: no password. Prod: as base, reboot and power-off without it | `edge-sudoers` |
| Host firewall | nftables on every image, inbound default drop; SSH, ICMP, DHCPv6 replies and container DNS accepted. Not loaded on an NFS root | `edge-firewall` |
| SBOM + CVE | SPDX 3.0.1 + sbom-cve-check + pinned NVD/CVEList SHAs (always-on in `edge-ai.conf`) | `meta-edge-distro/conf/distro/edge-ai.conf` |

## What's infrastructure-ready, enforcement deferred

| Surface | Status | What's missing |
|---|---|---|
| Module signing | `CONFIG_MODULE_SIG_FORCE=y`; in-tree modules and, on RZ/V2L, the four hand-installed Renesas modules are signed | Board test of `lockdown=integrity`, active on prod images |
| IMA/EVM | `CONFIG_INTEGRITY=y`, `IMA=y`, `EVM=y` | `ima_appraise=enforce` cmdline + signed policy chain |
| SELinux enforcing | MCS policy validated in permissive | `selinux=1 enforcing=1` boot with full AVC-clean policy set |
| TPM2 binding | Raspberry Pi 5: SLB9672 on RP1 SPI0 (`tpm_tis_spi`), `kas/tpm.yml` composed by the machine fragment, systemd built with `tpm2`, `tpm2-tools` on dev images. The other boards have no TPM | LUKS-volume key sealing flow; TPM-held device keys |

## What's deliberately deferred (prod tier scope)

- `stateless-rootfs` / writable `/etc` overlay policy
- LUKS-encrypted `/data` partition with TPM-sealed key
- Provisioning service that mints per-device credentials at first boot
- Fail2ban + intrusion detection (`meta-ids`)
- OpenSCAP profile scans + CI gate

## How to verify on-board

```sh
# Build-flag hardening (PIE / RELRO / SSP / FORTIFY) is asserted at build time —
# verify with `bitbake-getvar -r <recipe> SECURITY_CFLAGS` (see table above).
# No ELF-inspection tool (binutils/checksec) ships on the default image.

# Sysctl drops applied
sysctl kernel.dmesg_restrict kernel.kptr_restrict                # both 1, 2
sysctl fs.protected_symlinks fs.protected_hardlinks              # both 1

# Kernel hardening cmdline reached the kernel
cat /proc/cmdline | grep -o "init_on_alloc=1\|slab_nomerge\|randomize_kstack_offset=on"

# Login policy
grep -E "^(AllowUsers|PermitRootLogin|PasswordAuthentication)" /etc/ssh/sshd_config.d/*.conf
sudo -l                                                          # devel asks for password

# Audit running
systemctl status auditd
auditctl -l | head                                               # rules loaded
ausearch -k identity | tail                                      # try editing /etc/sudoers
```

## Scope notes

This is a public reference implementation. The password hash, SSH keys, and signing keys in your operator-private `kas/local.yml` are the only credentials that should exist for a given build. Do not share or commit `local.yml`.

This is a reference implementation with signed U-Boot FIT verification,
authenticated A/B roots, atomic signed updates with rollback, runtime
hardening, and SBOM plus CVE scanning. Hardware-rooted TF-A authentication,
measured boot, and resistance to an interactive U-Boot shell remain open work.
