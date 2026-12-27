# OP-TEE userspace — what ships, and how to select it

Design decisions and implementation reference for the normal-world OP-TEE
stack on the EDGE AI OS distro: the minimum attack surface control (1.a) of
[security-baseline.md](security-baseline.md).

This covers the **normal-world** half only: the client library, the
supplicant, and the Trusted Applications installed into the image. The
secure-world half — OP-TEE OS as BL32 in the firmware chain — is not
optional, and only its [TA signing key](#trusted-application-signing-key) is
covered here; see
[uboot-hardening.md](uboot-hardening.md) for the boot chain.

---

## Overview

`packagegroup-edge-optee` is the single entry point for OP-TEE userspace.
The RZ/V2L board include (`edge-board-smarc-rzv2l.inc`) names it in
`EDGE_MACHINE_EXTRA_INSTALL`, which `edge-image.bbclass` installs;
`smarc-rzv2l` is the only machine in this repo that wires BL32 (the
Raspberry Pi 5 has no OP-TEE), and every part of it is individually
selectable.

The packagegroup declares `COMPATIBLE_MACHINE` on itself, but BitBake does
not fail-soft on a `COMPATIBLE_MACHINE`-incompatible dependency: an image
on another machine listing it errors at parse with `Nothing provides
packagegroup-edge-optee`. Hence the per-board install list rather than a
distro-wide one, with the toggle applied inside it.

## Selection surface

Selection is not monolithic. Two variables, both declared in
`meta-edge-distro/conf/distro/include/edge-features.inc`:

| Variable | Default | Effect |
|---|---|---|
| `EDGE_ENABLE_OPTEE` | `1` | The whole normal-world stack. At `0` the packagegroup leaves the image entirely. |
| `EDGE_ENABLE_OPTEE_EXAMPLES` | `0` | Upstream demo TAs and their client applications (`optee-examples`). |

`optee-client` is the only unconditional member. It provides `libteec`,
`tee-supplicant`, and the `tee` group that owns `/dev/tee0` — without it
the secure world is unreachable from Linux, so it is not a choice.

`ta-rzv2l-rs` comes with it on dev and prod: the
[device signer TA](https://github.com/umair-as/ta-rzv2l-rs) and its
`signer-client`. The dev image adds `ta-probe`, which the TA repository's board
test uses (`make test BOARD_BINDIR=/usr/bin`). The recipe pins the TA to the
OP-TEE build in `optee-os`; the two move together.

The upstream demos are opt-in.

## Secure storage

`tee-supplicant` keeps secure storage in `/data/tee`
(`/etc/default/tee-supplicant`), because the rootfs is read-only and an update
replaces it. The signer's key pair lives there, so erasing `/data` gives the
device a new key. Normal-world root can delete or roll back this storage.

## Why the demo TAs are off by default

`optee-examples` is upstream's tutorial set (`hello_world`,
`secure_storage`, `random`, `aes`, …). Shipping it was the historical
default here; it is now opt-in, for three reasons:

1. **It is secure-world attack surface.** Each demo installs a loadable TA
   into `/lib/optee_armtz`. A TA runs in the secure world, above the
   kernel's privilege level — the one place in the system where the
   normal-world hardening in
   [`README.md`](../../README.md) does not reach.
2. **They are tutorial code with no product use.** Signing them with the
   image's own key makes the secure world accept them, which is right on a
   bench and wrong in a fielded image.
3. **Every shipped package is a CVE-tracking obligation.** Packages that no
   workload calls still appear in the SBOM, still surface in the CVE
   report, and still cost triage time — see
   [cve-triage.md](cve-triage.md).

None of this makes the demos bad; they are the fastest way to prove a TEE
works end to end after a BL32 or devkit change. It makes them a
bring-up tool rather than image content, so the build asks for them
explicitly:

```bash
make dev OPTEE_EXAMPLES=1
```

For a bench that always wants them, set the toggle in the operator-private
`kas/local.yml` instead of passing the flag on every build:

```
EDGE_ENABLE_OPTEE_EXAMPLES = "1"
```

## Trusted Application signing key

The OP-TEE core loads a TA only if its signature verifies against the one
public key built into BL32. Edge builds in its own key, never upstream's
`default_ta.pem`, whose private half is published:

| Variable (`edge-floor.inc`) | Default | Used by |
|---|---|---|
| `EDGE_OPTEE_TA_PUBLIC_KEY` | `keys/dev/optee/ta-signing.pub.pem` | `optee-os`, `optee-os-tadevkit`: built into the core |
| `EDGE_OPTEE_TA_SIGN_KEY` | `keys/dev/optee/ta-signing.key` | Recipes that build TAs: signs them |

`scripts/optee-ta-key-init.sh` generates the pair, and the RZ/V2L image,
bundle and bootloader targets run it when the public key is missing.
`optee-os` fails to compile if the core holds the default key or lacks the
configured one.

The private key is read in place and is not passed to `optee-os-tadevkit`,
which would copy it into the sysroot and sstate. The dev kit therefore still
exports `default_ta.pem`; a TA signed with it does not load. A TA built
outside BitBake needs the edge key, for example
`make TA_SIGN_KEY=<path>/ta-signing.key`.

- **Key change:** the key is part of BL32, so a new key needs a new FIP on the
  board as well as re-signed TAs. A board with an older FIP refuses them.
- **Production:** point both variables at a separate key pair, with the
  private half held off the build host.
- **xtest:** the "Test subkey verification" case fails by design. Its subkeys
  chain to the default key and their private halves are published in
  `optee_test`, so signing them would make the core trust published keys.

## Consequences of turning the stack off

`EDGE_ENABLE_OPTEE = "0"` is a wider change than dropping one
packagegroup, because two other things follow it:

| Follows the toggle | Where | Why |
|---|---|---|
| The xtest conformance slice (`packagegroup-edge-optee-test`) | `edge-image-dev.bb` | xtest against a TEE the image has no client stack for is dead weight. |
| `devel`'s membership of the `tee` group | `edge-users.inc` | The group is created by `optee-client`. `usermod` against a group that does not exist fails the rootfs task. |

The demos are not separately gated against it — with the packagegroup
gone, nothing installs them either way.

## Verifying a build

The resolved package set is the authoritative answer to "what is in this
image":

```bash
make shell   # then, inside:
bitbake-getvar -r packagegroup-edge-optee --value RDEPENDS:packagegroup-edge-optee
```

| Build | Resolves to |
|---|---|
| default | `optee-client ta-rzv2l-rs` |
| `OPTEE_EXAMPLES=1` | `optee-client ta-rzv2l-rs optee-examples` |
| `EDGE_ENABLE_OPTEE=0` | packagegroup absent from the image task graph |

## Verifying on-board

```sh
# Which TAs the image actually carries (UUID-named blobs)
ls /lib/optee_armtz/

# Supplicant running — required for secure storage and RPC
systemctl status tee-supplicant

# TEE reachable without sudo (devel is in the tee group)
id devel | grep -o 'tee'

# Demo TAs present only when the build opted in
command -v optee_example_hello_world
```

## Where the wiring lives

| File | Role |
|---|---|
| `meta-edge-distro/conf/distro/include/edge-features.inc` | Toggle declarations and defaults |
| `meta-edge-bsp/recipes-core/packagegroups/packagegroup-edge-optee.bb` | Member selection |
| `meta-edge-bsp/recipes-security/optee/optee-ta-trust.inc` | TA public key for the core and dev kit |
| `meta-edge-bsp/recipes-security/optee/optee-ta-signing.inc` | TA signing for recipes that build TAs |
| `meta-edge-bsp/conf/machine/include/edge-board-smarc-rzv2l.inc` | Names the packagegroup in `EDGE_MACHINE_EXTRA_INSTALL`, toggle-gated |
| `meta-edge-distro/classes/edge-image.bbclass` | Installs `EDGE_MACHINE_EXTRA_INSTALL` |
| `meta-edge-bsp/recipes-core/images/edge-image-dev.bb` | xtest slice, dev tier only |
| `meta-edge-distro/conf/distro/include/edge-users.inc` | `tee` group membership for `devel` |
| `kas/optee-examples.yml` | Capability fragment behind `OPTEE_EXAMPLES=1` |
