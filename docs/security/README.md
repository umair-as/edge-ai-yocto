# EDGE AI OS — Security Posture

All three boards use signed RAUC updates and dm-verity. Their boot trust
boundaries differ.

- On RZ/V2L and Raspberry Pi 5, U-Boot checks the signed FIT containing
  the kernel, DTB and root hash. RZ/V2L leaves TF-A trusted board boot off.
  Pi firmware loads U-Boot without authentication.
- [Arduino VENTUNO Q](../dev/emmc/ventuno-q.md) uses systemd-boot and
  per-slot UKIs. Without Secure Boot, verity detects corruption but cannot
  authenticate the root hash against an attacker who replaces the UKI.

Documents here:

- [`README.md`](README.md) — this orientation page.
- [`security-baseline.md`](security-baseline.md) — the security baseline:
  model delivery, accelerator isolation, the reach of a compromised inference
  container, and the per-control status of the platform.
- [`uboot-hardening.md`](uboot-hardening.md) — U-Boot surface-reduction
  architecture, feature tokens, and per-symbol rationale.
- [`selinux-101.md`](selinux-101.md) — reading labels and denials, and how
  SELinux is configured on this distro.
- [`optee-userspace.md`](optee-userspace.md) — what the normal-world OP-TEE
  stack ships, the four selection toggles, and why the demo TAs are opt-in.
- [`cve-triage.md`](cve-triage.md) — reading the CVE report, the
  `CVE_STATUS` triage workflow (`python3 scripts/sbom-cve report`), and the
  disposition policy (vocabulary, target verification, invalidation
  triggers). Also the SBOM package and license inventory.
- [`vuln-handling.md`](vuln-handling.md) — how a finding is assessed (the
  reachability ladder), fixed, verified and recorded, and the release gate. The
  decisions behind it: [ADR-0013](../adr/0013-vulnerability-handling-cadence-and-release-gate.md).
- [`vex-and-cve-status.md`](vex-and-cve-status.md) — what each disposition
  asserts publicly: keyword → VEX mapping, why `SPDX_INCLUDE_VEX = "all"`,
  fix vs not-affected vs mitigation vs risk acceptance, and the
  coarse-justification caveat.
- [`kernel-config/`](kernel-config/README.md) — per-board prod snapshots and the kernel-hardening-checker gate.
- [`kernel-cve-triage.md`](kernel-cve-triage.md) — configuration review of
  kernel CVEs, its validation gate, which verdicts are safe to record, and
  moving the kernel version.
- [`vuln-mgmt-architecture.md`](vuln-mgmt-architecture.md) — the
  report pipeline, reconciliation, archived release monitoring and coverage limits.

## What's enabled today (current image)

| Surface | Mechanism | Recipe / config |
|---|---|---|
| Boot integrity | U-Boot verifies image-specific signed FITs (`sha256,rsa4096:edge-fit-dev`) on RZ/V2L and Pi 5. VENTUNO Q boots a UKI without Secure Boot | `meta-edge-bsp/recipes-bsp/{trusted-firmware-a,u-boot,...}`, per-board U-Boot bbappends under `meta-edge-bsp/dynamic-layers/`, `meta-edge-distro/classes/edge-verity-image.bbclass` |
| Build-time userspace hardening | `security_flags.bbclass` (auto-inherit via `defaultsetup.conf`) — PIE / SSP-strong / FORTIFY_SOURCE / Wformat | distro-wide; verify `bitbake-getvar -r <recipe> SECURITY_CFLAGS` |
| Default credentials | `extrausers` with `EDGE_DEFAULT_PASSWORD_HASH` from operator's `kas/local.yml` (gitignored). Build fails noisily if unset. For the serial console and sudo only. | `meta-edge-distro/conf/distro/include/edge-users.inc`, `kas/local.yml.example` |
| Login policy | `root` shell allowed on physical serial only; SSH denies root, allows `devel` (in `wheel` group). SSH accepts keys only, the serial console asks for the password, on every image. | `edge-sshd-hardening` ships `sshd_config.d/99-edge-hardening.conf`; `edge-sudoers` permits passwordless sudo on dev. See [tier exceptions](security-baseline.md#3-credentials-and-authentication) |
| Kernel hardening | KASLR + kstack randomization, init-on-{alloc,free}, slab-freelist-{random,hardened}, hardened usercopy, stack-protector-strong, kexec off, /proc/kcore off, ldisc_autoload off, unpriv BPF off-default. LSM stack `lockdown,yama,landlock,selinux,bpf`. The KSPP gate requires a board baseline when `EDGE_KERNEL_DEV_FRAGMENTS` differs from `1`. VENTUNO Q has a baseline but no prod image. | `meta-edge-bsp/recipes-kernel/linux/files/cfg/security-hardening.cfg`, applied to every kernel provider via `edge-kernel-policy.inc`; baselines in `files/khc/`; snapshot in [`kernel-config/`](kernel-config/README.md) |
| Kernel cmdline (boot args) | The signed FIT on RZ/V2L and Pi or the UKI on VENTUNO Q carries dm-verity geometry and hardening arguments | `meta-edge-distro/classes/edge-verity-image.bbclass` |
| Runtime rootfs integrity | Read-only ext4 with appended dm-verity tree; root hash authenticated only on the signed FIT path | `edge-verity-image.bbclass`, RAUC raw slots, `fitImage-A/B` |
| Sysctl drops | CIS L1 — dmesg/kptr restrict, unpriv BPF off (userns left enabled for rootless containers), ptrace_scope=1, protected_{symlinks,hardlinks,fifos,regular}, rp_filter, no ICMP redirects, no source route, no IP forward, SYN-cookies on, log_martians | `meta-edge-bsp/recipes-core/edge-sysctl-hardening/files/70-edge-hardening.conf` |
| Auditd ruleset | identity (passwd/group/shadow/sudoers), logins (wtmp/btmp/utmp/lastlog), sshd policy, kernel modules, time changes, network policy files, RAUC slot state, locked with `-e 2` | `meta-edge-bsp/recipes-security/edge-audit/files/10-edge.rules` |
| journald | persistent storage, bounded size (200M / 50M segments / 10 files), Forward{Syslog,KMsg,Wall}=no, rate-limited; integrity via `journalctl --verify` hash chain (FSS deprecated upstream) | `meta-edge-bsp/recipes-core/edge-journald-hardening/` |
| Sudo | Base: `%wheel ALL=(ALL:ALL) ALL`, password required. Dev: no password. Prod: as base, reboot and power-off without it | `edge-sudoers` |
| Host firewall | nftables on every image, inbound default drop; SSH, ICMP, DHCPv6 replies and container DNS accepted. Not loaded on an NFS root | `edge-firewall` |
| SBOM + CVE | SPDX 3.0.1 + sbom-cve-check + pinned NVD/CVEList SHAs (always-on in `edge-ai.conf`) | `meta-edge-distro/conf/distro/edge-ai.conf` |

## What's infrastructure-ready, enforcement deferred

| Surface | Status | What's missing |
|---|---|---|
| Module signing | `CONFIG_MODULE_SIG_FORCE=y`; in-tree modules and, on RZ/V2L, the four hand-installed Renesas modules are signed | Integrity lockdown observed on RZ/V2L and Pi 5 prod. VENTUNO Q prod remains unverified. |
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

Keep operator settings and private keys out of version control. Review
[credentials and bundle keys](security-baseline.md#3-credentials-and-authentication)
before distributing images. Hardware-rooted authentication and measured
boot remain open work.
