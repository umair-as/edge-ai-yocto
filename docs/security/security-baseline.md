# Security baseline for edge AI

This baseline describes the controls in EDGE AI OS and the limits of each
claim. Check `/etc/buildinfo` for the board, tier and build ID before comparing
an installed system with an image audit. The configurations below are
engineering defaults. They do not establish compliance with a standard.

## Edge AI surface

### Model and payload delivery

RAUC signs platform updates. Operator-provisioned inference payloads live
on persistent `/data` and survive A/B updates. A platform rollback can
therefore leave a model paired with an incompatible runtime. Verify the
model format and runtime version independently.

The inference Quadlets check that required files exist and mount payloads
read-only. A read-only mount prevents modification through that mount.
It cannot verify who supplied the payload. The [ModelPack
prototype](../drp-ai/model-delivery.md) demonstrates signature verification
separately from these services. See [ADR-0010](../adr/0010-model-artifact-delivery.md)
for the delivery and signing boundaries.

The Quadlets use `docker.io/library/debian:trixie-slim` with `Pull=missing`.
The tag is mutable. A platform SBOM alone cannot establish the identity or
vulnerability status of the pulled container, model or external libraries.

### Accelerator isolation

The dedicated `edge-ctr` principal runs rootless Podman with a persistent
home under `/data/edge-ctr`. Container UID 0 maps to this unprivileged user.
The subordinate ranges for `edge-ctr` and `devel` are disjoint.
`GroupAdd=keep-groups` retains supplementary groups for device access.
SELinux MCS runs permissive by default. Denials are logged without blocking
the operation.

### What a compromised inference container can reach

| Quadlet | Device and host access | Isolation limits |
|---|---|---|
| [RZ/V2L DRP-AI](../../meta-edge-bsp/recipes-support/drpai-tvm-quadlet/files/drpai-inference.container) | `/dev/drpai0`, `/dev/udmabuf0`, read-only `/data/drpai` | Exposes the accelerator and buffer driver interfaces. Uses the default rootless network. |
| [Pi 5 DX-M1](../../meta-edge-bsp/dynamic-layers/meta-deepx-m1/recipes-support/edge-dxm1-quadlet/files/dxm1-inference.container) | `/dev/dxrt0`, the daemon socket under `/run/dxrt`, read-only `/data/dxm1` | Shares the host PID namespace for daemon liveness checks. Host process information can be visible. Uses the default rootless network. |
| [VENTUNO Q Hexagon](../../meta-edge-bsp/dynamic-layers/qcom/recipes-support/edge-qnn-htp-quadlet/files/qnn-htp-inference.container) | `/dev/fastrpc-cdsp`, `/dev/dma_heap/system`, read-only host `/usr`, Qualcomm data and `/data/qnn-htp`, writable output directory | Unmasks `/sys/firmware`. Uses `Network=none`, drops all capabilities and sets `NoNewPrivileges=true`. |

## Platform controls

### 1. Minimum attack surface and hardening

| Control | Implementation and verification |
|---|---|
| 1.a — Service selection | Check the selected image manifest and running services. Development tooling and accelerator support vary by tier and machine. See [U-Boot hardening](uboot-hardening.md) for the bootloader surface. |
| 1.b — Build flags | Check `SECURITY_CFLAGS` on the individual recipe. The distro inherits OE-Core security flags. Vendor binaries require separate review. |
| 1.c — Kernel | [Shared policy](../../meta-edge-bsp/recipes-kernel/linux/edge-kernel-policy.inc) checks mandatory symbols after configuration. The KSPP gate runs when `EDGE_KERNEL_DEV_FRAGMENTS` differs from `1`. Explicitly enabling debug fragments on prod bypasses that gate. [Production baselines](kernel-config/README.md) cover all three boards. For VENTUNO Q this is configuration evidence only, since its prod image is refused. |
| 1.d — Sysctl baseline | `edge-sysctl-hardening` supplies the defaults. Check effective values with `sysctl`, including `kernel.yama.ptrace_scope` and `kernel.unprivileged_bpf_disabled`. |
| 1.e — Rootfs | A/B images mount the active dm-verity root read-only. Check `findmnt /` and the active mapping. |
| 1.f — Firewall | Inspect `nft list ruleset`. The host input policy drops unsolicited traffic by default and permits SSH. Forwarded container ports need separate review. The firewall is skipped on NFS root. |

Check `/sys/kernel/security/lockdown` for the active mode. Hardware samples
on prod RZ/V2L build `20261227175815` and Pi 5 build `20261227182130` both
reported `none [integrity] confidentiality`.

### 2. Known vulnerabilities at release

Every image produces SPDX and Yocto CVE reports using pinned advisory
inputs. [Vulnerability management](vuln-mgmt-architecture.md) covers
`make cve`, optional rootfs scanning and archived rescans. The release
decision requires [evidence review](vuln-handling.md). A successful build
alone says nothing about the absence of critical findings.

### 3. Credentials and authentication

- [Account configuration](../../meta-edge-distro/conf/distro/include/edge-users.inc)
  installs the **same operator-supplied password verifier** for `root` and
  `devel`. The build validates the hash format. Reusing the image shares
  this credential across devices. A readable image permits offline password
  guessing. There is no per-device password provisioning in this path.
- SSH permits `devel` with a public key installed on the verity root.
  Root login and password authentication over SSH are disabled. Passwords
  remain relevant to physical console recovery and sudo.
- Dev permits passwordless sudo. Base and prod require a password for
  ordinary wheel access. Prod also allows passwordless reboot and power-off.

**Image audit.** Inspect the exact filesystem that will ship. Compare the
two shadow entries without printing hashes, inspect the authorized keys
and check the SSH drop-in. Verify runtime policy separately with `sshd -T`.
Check for OTA keys as described in §5. A password verifier and a private
decryption key expose different risks even when both are intentional.

### 4. Data at rest

dm-verity checks rootfs integrity against the boot-supplied hash. Its
authenticity depends on the boot path in §6. The persistent `/data` volume
is outside that mapping. The presence of cryptsetup or TPM2 tooling does
not encrypt that volume or seal its keys.

### 5. Data in transit

SSH uses hybrid key exchange and authenticated encryption. Check
[the SSH policy](../../meta-edge-bsp/recipes-security/edge-sshd-hardening/files/sshd_hardening.conf)
against the effective server settings. RAUC can stream over mutually
authenticated HTTPS when supplied with a device identity and trusted CA.
Local bundle installs still require signature verification.

| Default profile | Bundle and key handling |
|---|---|
| Dev | `crypt` uses a shared file-based recipient key at `/etc/ota/bundle-decrypt.key`. Anyone with a copy can decrypt bundles for that recipient. Protect the image and any unencrypted transition bundle as key material. |
| Prod | Signed `verity` bundles have readable payloads. [The OTA credential recipe](../../meta-edge-bsp/recipes-ota/ota-certs/ota-certs_1.0.bb) rejects files containing a private-key marker in its installed `/etc/ota` tree. Audit the entire assembled image separately. |

Also check `/etc/ota/device.key` when provisioning an mTLS client from
`EDGE_OTA_CERT_DIR`. This client key authenticates a device to the update
server. It serves a different purpose from the bundle recipient key.

Static checks on RZ/V2L and Pi 5 prod builds identified in §1 found no
`/etc/ota/bundle-decrypt.key`. VENTUNO Q dev build `20261227144739` contained
that file. Within each image the two accounts used the same password verifier.
These checks describe the named images before deployment.

### 6. Integrity protection

| Board | Trust boundary |
|---|---|
| RZ/V2L | U-Boot verifies signed FIT configurations containing the kernel, slot DTB and root hash. TF-A trusted board boot is disabled. |
| Raspberry Pi 5 | U-Boot verifies the signed FIT. Firmware loads U-Boot without authenticating it. |
| VENTUNO Q | UEFI and systemd-boot select a per-slot UKI. Secure Boot is off. dm-verity detects corruption, but an attacker who replaces the UKI can replace the root hash. |

The [image class](../../meta-edge-distro/classes/edge-image.bbclass)
rejects a prod image with an unanchored root hash unless explicitly allowed.
That exception cannot supply a missing kernel hardening baseline.
The shared kernel policy requires signed modules. Module signing does
not authenticate the bootloader or enforce userspace IMA appraisal.

### 7. Data minimisation

OTA is operator-triggered. Review application telemetry separately, including
any network-enabled container.

### 8. Availability and resilience

**8.a — A/B rollback.** RZ/V2L and Pi 5 use U-Boot boot-attempt counters.
VENTUNO Q uses systemd-boot entry counting. A successful slot switch
does not exercise automatic recovery. See the [rollback test
plan](../dev/ota/rollback-test-plan.md).

Check the selected watchdog device and timeout on the running board.
Persistent journald storage has configured size limits.

### 9. Denial-of-service resistance

Review `net.ipv4.tcp_syncookies`, SSH connection limits and journald rate
limits on the target. These controls limit specific resources. They provide
no guarantee against exhaustion of the network link.

### 10. Limiting the impact of a compromise

Check loaded audit rules with `auditctl -l`, SELinux mode with `getenforce`
and [accelerator access](#accelerator-isolation) against the deployed
Quadlet. Local `journalctl --verify` checks journal consistency. It cannot
prove that a privileged attacker preserved the full log history.

### 11. Security-relevant records

Record the build ID, booted slot, kernel release and bundle manifest with
the audit evidence. The build timestamp identifies a build. Use artifact
digests to verify byte identity.

### 12. Secure updates

RAUC verifies the bundle against the configured CA, independently of
transport. A running system installs to the inactive slot and reboots to
select it. Verify the new slot, root hash and boot status before reusing
the previous slot. See [OTA updates](../dev/ota/README.md).

### 13. Erasing data and settings

An A/B update preserves `/data`. Decommissioning must explicitly cover
persistent payloads, container storage, credentials and both slots.

## Vulnerability handling process

[ADR-0013](../adr/0013-vulnerability-handling-cadence-and-release-gate.md)
defines the review cadence and release gate. Retain the release SBOM,
advisory revisions, scanner identity and dispositions. Rescan against
fresh feeds and review exploitation signals independently. The reference
platform makes no response-time or support-lifetime commitment. A deploying
organization owns report intake, disclosure and its support policy.
