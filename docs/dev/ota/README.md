# A/B OTA updates (RAUC + U-Boot)

How the edge distro ships updates: two rootfs slots, atomic RAUC install to the
inactive one, and automatic bootloader rollback if the new slot fails to boot.

This guide covers RZ/V2L and Raspberry Pi 5. Arduino VENTUNO Q uses
[systemd-boot and per-slot UKIs](../emmc/ventuno-q.md#updates).

The failure-mode
test campaign that validates it lives in
[`rollback-test-plan.md`](rollback-test-plan.md); the architectural
decisions are in [`adr/0005-image-class-ota-backend.md`](../../adr/0005-image-class-ota-backend.md)
and [`adr/0006-emmc-gpt-boot-target.md`](../../adr/0006-emmc-gpt-boot-target.md).

## Layout

| Partition | Role |
|-----------|------|
| `mmcblk0p1` (`/boot`) | Shared filesystem containing signed `fitImage-A` and `fitImage-B` |
| `mmcblk0p2` (rootfs A, `rootfs.0`) | Slot A ext4 data + appended Merkle tree |
| `mmcblk0p3` (rootfs B, `rootfs.1`) | Slot B ext4 data + appended Merkle tree |
| `mmcblk0p4` (`/data`) | Persistent state, shared across slots |

`/boot` is shared, but each slot has its own FIT. The FIT signature covers the
slot's kernel, DTB, root hash, and `dm-mod.create` policy.

The mechanism is the same on every board; what differs per board:

| Board (`BOARD=`) | `/boot` | U-Boot env template | Slot FIT load |
|---|---|---|---|
| `rzv2l` | ext4 | `files/rauc-uboot-env.defaults.in` | `ext4load mmc 0:1` |
| `raspberrypi5` | FAT (shared with the firmware files) | `files/raspberrypi5/rauc-uboot-env.defaults.in` | `fatload mmc 0:1` |

Board facts (env offset, slot devices, FIT addresses) live in
`meta-edge-bsp/conf/machine/include/edge-board-<machine>.inc`.

## Mechanism

RAUC drives the install; U-Boot's environment state machine drives slot
selection and rollback.

- **RAUC** (`meta-edge-bsp/recipes-ota/rauc/files/system.conf`): `bootloader=uboot`,
  `boot-attempts=3`, slots `rootfs.0`/`A` and `rootfs.1`/`B`. Install marks the
  target slot bad *before* writing and active *only* after a fully successful
  install (write + hooks).
- **U-Boot** (the board's `rauc-uboot-env.defaults.in` under
  `meta-edge-bsp/recipes-bsp/u-boot/files/`): `rauc_select_slot` walks `BOOT_ORDER`, picks the first slot with
  `BOOT_<slot>_LEFT > 0`, decrements that counter, and `saveenv`s the decrement
  **before** `bootm` — so a slot that hangs or crashes mid-boot still consumes an
  attempt. When a slot's counter hits 0, the next slot in `BOOT_ORDER` is tried.
  `rauc_validate_slot` resets the counters and reboots if no slot has attempts
  left (the both-bad backstop).
- **Confirm** (`rauc-mark-good.service`, upstream meta-rauc): on a good boot it
  resets the booted slot's counter, making it sticky. It runs **early and
  unconditionally** — it does not gate on workload health.

### Update flow

1. `rauc install bundle.raucb` — verify signature, mark the target bad, raw-write
   `ext4.verity`, atomically replace only its signed FIT, mark its environment
   flag verity-ready, then activate it.
2. Reboot — U-Boot selects the new slot, decrements its counter, boots it.
3. On a healthy boot, `rauc-mark-good` resets the counter; the slot is now
   sticky. On a failed boot, the counter exhausts and U-Boot falls back.

## Rollback semantics

Rollback is **boot-count / bootchooser level** — it triggers on a slot that
fails to *boot*, not on a workload that fails *after* boot.

- **Caught:** a slot that panics or fails before `rauc-mark-good` runs. The
  kernel is built with `CONFIG_PANIC_TIMEOUT=10`, so a panicking slot self-reboots
  in 10 s and re-enters U-Boot with the counter already decremented; after
  `boot-attempts` failures U-Boot boots the other slot. No `panic=` cmdline arg
  or watchdog dependency is needed.
- **Not caught:** a slot that boots far enough for the early `rauc-mark-good` to
  run, then whose *workload* fails. The counter is already reset, so no revert.
  Health-gated confirm-boot (`virtual-ota-confirm-boot`) is deferred — see
  ADR-0005. "Automatic rollback" here means boot integrity, not application
  health.

## Hardware validation

| Board | Install + slot switch | Failure → rollback matrix ([test plan](rollback-test-plan.md)) |
|---|---|---|
| `rzv2l` | validated 2026-07 | T1, T2, T3, T6, T7, T8 PASS (2026-07) |
| `raspberrypi5` | validated 2026-09-15 | not run on this board |

The matrix covers:

| Path | Test |
|------|------|
| Corrupt slot → bootcount revert to last-good | T1 |
| Same, as-shipped cmdline (no `panic=`) — `CONFIG_PANIC_TIMEOUT` self-reboots | T2 |
| Interrupted install (daemon killed mid-write) leaves the active slot intact | T3 |
| Failed post-install hook aborts the install; target never activated | T6 |
| Both-slots-exhausted backstop self-heals | T7 |
| Workload failure after boot does **not** revert (documents the gap) | T8 |

On the Pi 5 the post-install hook writes the target slot's signed FIT to the FAT
`/boot`, U-Boot boots `conf-B`, the slot is marked good and the late-fallback policy
marks A bad, as on RZ/V2L; it runs the same slot-selection macros and RAUC
configuration from its own env file. Power-loss atomicity (mid-write, mid-env-write)
rests on RAUC's atomic marking and the redundant U-Boot env and has not been run on
hardware on either board.

## Kernel and root-hash coupling

A bundle always carries the rootfs plus both image-specific FIT artifacts. The
post-install hook writes only the target slot FIT, and fails before activation
if it is absent. This makes the kernel, modules, DTB, root hash, and verity
geometry one release unit.

The requirement comes from an earlier hardware failure where a rootfs-only
bundle used modules built against a different shared kernel:

- The kernel version string is identical, so **vermagic passes and the module
  loader accepts** the drifted out-of-tree modules (`vspm`, `mmngr`, `drpai`,
  `mmngrbuf`, `u_dma_buf`).
- `resolve_symbol` then links them against a mismatched symbol table, corrupting
  a kernel list; `CONFIG_DEBUG_LIST` catches it as
  `kernel BUG at lib/list_debug.c:29` → `Kernel panic`.
- The panic reboots (via `CONFIG_PANIC_TIMEOUT`); after `boot-attempts` the
  bootcount reverts to the previous slot. Observed on RZ/V2L hardware (2026-07-09): a
  freshly-installed slot panicked at t≈10 s in `systemd-modules-load` and rolled
  back automatically.

The paired-FIT bundle closes that coupling gap. During migration, a slot without
an `EDGE_VERITY_<slot>=1` marker may still use the legacy shared FIT. Updating
both slots removes that transitional path from normal selection.

### Migration from the pre-verity layout

Flash one complete WIC image before installing verity bundles. The old running
system declares RAUC slots as `type=ext4`; handler selection uses that installed
configuration and is not changed by the incoming rootfs. The new baseline
declares `type=raw`, contains both slot FITs, and has SELinux labels applied
before its Merkle trees are generated. Once that baseline is running, normal
RAUC A/B updates remain supported.

## Building and installing a bundle

```bash
make bundle BOARD=<board>             # -> <build-dir>/tmp/deploy/images/<machine>/edge-image-dev-bundle.raucb
make bundle BOARD=<board> SBOM_CVE=1  # + SPDX SBOM and sbom-cve-check report of the bundled rootfs
```

The build directory is `build/<BOARD>/`.

The image SBOM and CVE report are separate tasks of the image recipe, after
`do_image_complete`, which is all a bundle needs. A dev bundle therefore skips
them unless `SBOM_CVE=1` is set; a prod-profile bundle always produces them,
next to the bundle in the same deploy directory.

On the target (device `/data` is not user-writable — stage in the operator's
home, which is `/data`-backed):

```bash
scp -i ~/.ssh/edge_devel edge-image-dev-bundle.raucb devel@<board>:/home/devel/
sudo rauc install /home/devel/edge-image-dev-bundle.raucb
sudo reboot                       # flips to the new slot
# On prod: rauc install without sudo, then: sudo systemctl reboot
```

Notes:

- The full ext4 write to the slot's SD/eMMC device takes several minutes; the `rauc.service` daemon
  completes the install even if the `rauc install` client is disconnected —
  track completion with `journalctl -u rauc.service` by installation ID.
- mTLS HTTPS streaming install is wired and hardware-validated. `rauc install
  https://<host>/bundles/<bundle>.raucb` streams the bundle over TLS with a
  client certificate — RAUC starts an NBD server, reads the remote bundle in
  place, and writes straight into the inactive slot. No local copy of the
  bundle is needed, so a 253 MB bundle installs on a device with no room to
  stage it.

  The transfer drops privileges to the `ota` user (`sandbox-user=ota` in
  `system.conf`); the bundle signature is verified over the stream before any
  slot is touched.

  The device identity is **not** shipped by default. Provision it by staging a
  CA cert, client cert and key into one directory and pointing the build at it:

  ```bash
  scripts/ota/stage-device-certs.sh \
      --ca ca.crt --cert <device>.crt --key <device>.key
  # then, in kas/local.yml:
  #   EDGE_OTA_CERT_DIR = "<staged-dir>"
  ```

  The script refuses material that would fail at handshake time — key not
  matching the cert, a chain that does not verify against the CA, or an expired
  cert — because those otherwise surface only as a TLS error mid-install. The
  files land in `/etc/ota` as `root:ota`, with the key at `0640` so the
  sandboxed transfer user can read it.

## Encrypted bundles (crypt format)

**Status: on by default, hardware-validated 2026-09-04.** A transition release
(encryption-ready image, bundle still `verity`) and a crypt release both
installed over ordinary OTA on RZ/V2L hardware — not a reflash — booted, and
passed the verity and smoke check suites on both slots. `system.conf`
carries `bundle-formats=verity crypt` and an `[encryption]` block, the
recipient key installs as `/etc/ota/bundle-decrypt.key` with mode `0640`, and
the kernel side is verified against a built config.

Getting there surfaced a real defect, not just a missing test: `rauc
encrypt`'s internal signature self-verify never loads `system.conf` (RAUC
registers that subcommand with no config), so it falls back to OpenSSL's
default S/MIME-sign purpose check rather than this project's
`check-purpose=codesign` policy. The dev signer leaf's original
codeSigning-only EKU failed that self-check unconditionally — no `crypt`
bundle could have been built from the pre-fix PKI, regardless of image
content. Fixed by widening the leaf EKU to `codeSigning,emailProtection`
(`scripts/rauc-init-certs.sh`); RAUC's own on-device codesign purpose check
only requires codeSigning to be present, not exclusive, so the on-device gate
is unaffected. See `docs/adr/0009-rauc-encrypted-bundle-key-lifecycle.md`
"Implementation status" for the full account.

Bundles are `crypt` format by default: signed, integrity-protected, and the
payload is confidential — RAUC encrypts the payload SquashFS with AES-256
(`aes-cbc-plain64`) and CMS-envelopes the manifest carrying that key to a set
of recipient certificates. The device decrypts with the matching private key,
via the kernel's dm-crypt target stacked under the existing dm-verity mapping.
`verity` format (signed and integrity-protected, payload readable by anyone
holding the file) is available by explicit override, not the default.

The recipient PKI is independent of the bundle-signing PKI: signatures still
chain to `/etc/rauc/ca.cert.pem`, and encryption is a separate set of
certificates.

The bundle keeps its usual filename — `rauc encrypt` runs in place, so the
key-bearing intermediate (a crypt bundle whose manifest still holds the
plaintext payload key) is never deployed.

### First build: generate the dev PKI

Every default build now depends on it — `ota-certs`' `do_install` and
`edge-bundle`'s `do_bundle` both `bbfatal` with a pointer back to this script
if `keys/dev/rauc/` doesn't have the recipient key yet (`make base`/`dev`/
`prod`/`bundle` all print an advisory heads-up first if it's missing):

```bash
scripts/rauc-init-certs.sh
```

Idempotent: verifies every existing artifact's pairing on every run (a
partial deletion — only the signer key removed, say — regenerates just that
one file and re-checks the pair; a fully-present set is checked for pairing,
not skipped) rather than only generating what's absent and trusting the rest.

### Rolling out to an already-fielded pre-crypt device

A device already in the field on an older, pre-crypt image has neither the
recipient key nor the widened `bundle-formats` allowlist, so the first
encrypted bundle it is offered would be rejected. That rollout needs the
two-step sequence below. **A fresh flash of a current, crypt-default image
needs none of this** — the key and allowlist are already on it, and the first
bundle it is ever offered can be `crypt` immediately.

1. **Transition release — encryption-ready image, bundle pinned to the
   format the device already accepts.**

   For a dev image, use the transition flag for one bundle build.

   ```bash
   make bundle BOARD=rzv2l IMAGE=dev RAUC_TRANSITION=1
   ```

   Replace `rzv2l` with the target board. The flag sets only
   `EDGE_RAUC_BUNDLE_FORMAT = "verity"`. Protect the bundle like a private
   key because its unencrypted payload contains the dev recipient key.

   The image now carries `/etc/ota/bundle-decrypt.key` and a
   `bundle-formats=verity crypt` allowlist; the bundle is still verity, so
   the fielded device accepts it. Install it over the normal OTA path.

2. **Once the device is on that image, omit `RAUC_TRANSITION=1`.** Bundles become
   `crypt`; the device already holds the key and already accepts the format.

   ```bash
   make bundle
   ```

3. **Optional later hardening**, once no device in the fleet still needs a
   verity fallback slot. Narrowing the allowlist stops a device accepting
   unencrypted bundles at all:

   ```
   EDGE_RAUC_BUNDLE_FORMATS = "crypt"
   ```

   `rauc-conf-edge`'s `do_install` cross-checks this against the bundle
   format actually being built and `bbfatal`s if they disagree — e.g. a
   narrowed `FORMATS = "crypt"` left in place alongside a stray
   `EDGE_RAUC_BUNDLE_FORMAT = "verity"` transition override from step 1.

   This is fail-closed and one-way in practice: a device that accepts only
   `crypt` can no longer be reached by a verity bundle, so it is safe only
   once every device in the fleet is past step 2 above. It also requires
   another image update to take effect, since the allowlist ships in the
   image.

### Prod images

Encryption defaults to off on prod. It needs a private key on the device, the
file-based key is the same on every device, and `ota-certs` fails a prod build
that would install one. Prod bundles are signed and use the `verity` format, so
a device must accept `verity` (the default list does). With a device key in a
PKCS#11 token, set `EDGE_ENABLE_RAUC_BUNDLE_ENCRYPTION = "1"` and an empty
`EDGE_RAUC_DECRYPT_KEY_SRC`.

### Turning it off

`EDGE_ENABLE_RAUC_BUNDLE_ENCRYPTION = "0"` opts back out to the old
verity-only, unencrypted-by-default posture. `edge-floor.inc` defaults the
recipient paths to what `rauc-init-certs.sh` wrote, so no other override is
required for the dev flow either way; `kas/local.yml.example` lists every
override, including the PKCS#11 variant.

### What the operator supplies

| Artifact | Default source | Lands on device as |
|---|---|---|
| Recipient certs, `rauc encrypt --to` | `keys/dev/rauc/rauc-recipients.pem` | not installed — build-host only |
| Recipient private key | `keys/dev/rauc/rauc-recipient.key` | `/etc/ota/bundle-decrypt.key`, `root:ota`, `0640` |
| Recipient cert | `keys/dev/rauc/rauc-recipient.cert.pem` | `/etc/ota/bundle-decrypt.cert.pem`, `root:ota`, `0644` |

`cert=` is optional in RAUC's `[encryption]` block; it only speeds recipient
lookup. `key=` is mandatory and may instead be a `pkcs11:` URI, in which case
no key file is installed.

Build-time guards fail the build rather than emit a bundle no device can
install: a `bundle-formats` list without `crypt`, a `bundle-formats` list that
disagrees with the format the bundle recipe is actually building, or an
`[encryption] key=` filesystem path that nothing provisions into the image.
On a build that actually emits a crypt bundle, a missing or unset recipients
file is also fatal. The transition build (step 1 above) emits `verity`, so
the encryption pass is skipped entirely — `rauc encrypt` refuses a non-crypt
input — and the build logs a note saying the bundle it produced is
unencrypted.

### Known limits

- One shared recipient key for the whole fleet in the dev flow. Planned
  rotation is possible by encrypting to the old and new recipients during an
  overlap window, but both A/B slots must migrate before the old recipient is
  removed. A compromised shared key cannot be recovered securely over a bundle
  it can decrypt; that case requires trusted reprovisioning or reflashing.
  Per-device recipients require a build-external encryption step.
- The recipient private key sits in the rootfs, protected by file permissions
  and the read-only dm-verity mapping. Binding it to the device (PKCS#11 via
  OP-TEE or TPM2) is the L5 work described in
  [ADR-0003](../../adr/0003-block-layer-integrity-confidentiality.md).
- Adaptive updates (`EDGE_RAUC_ADAPTIVE`) have not been exercised against a
  crypt bundle.

The recipient-key lifecycle, including rotation, rollback-slot compatibility,
and the production per-device direction, is recorded in
[ADR-0009](../../adr/0009-rauc-encrypted-bundle-key-lifecycle.md).

## References

- [`rollback-test-plan.md`](rollback-test-plan.md) — failure-injection tests + results.
- [`adr/0005-image-class-ota-backend.md`](../../adr/0005-image-class-ota-backend.md) — backend abstraction, deferred confirm-boot.
- [`adr/0006-emmc-gpt-boot-target.md`](../../adr/0006-emmc-gpt-boot-target.md) — boot layout, env location.
- [`security/uboot-hardening.md`](../../security/uboot-hardening.md) — U-Boot env + bootcount variables.
- `meta-edge-bsp/recipes-ota/rauc/files/system.conf`, `.../rauc-uboot-env.defaults.in` — the wiring.
