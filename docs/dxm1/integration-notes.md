# DX-M1 integration notes

How the accelerator is exposed to userspace on EDGE AI OS, and why the
shape mirrors the DRP-AI integration (`docs/drp-ai/integration-notes.md`).

## Service identity and device policy (`edge-dxm1-runtime`)

- System user and group `dxrt`, static uid/gid 609
  (`meta-edge-distro/files/passwd`, `files/group`; `USERADD_ERROR_DYNAMIC`
  makes an unpinned id a build error).
- `/etc/udev/rules.d/71-edge-dxm1.rules`: `/dev/dxrt*` is `root:dxrt 0660`.
  The vendor's `99-dx-dma.rules` (world-writable node) is removed at
  `do_install` of `dx-driver`.
- `dxrtd.service` runs `/usr/bin/dxrtd` as `dxrt:dxrt` with
  `StateDirectory=dxrt`, `ProtectSystem=strict`, `NoNewPrivileges`,
  `RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6` and the usual
  namespace/personality restrictions; `ConditionPathExistsGlob=/dev/dxrt*`
  so a board without the card has no failed unit. It replaces the vendor's
  SysV `dxrt-init`. The `dev-dxrt0.device` unit starts it whenever the node
  appears, so a late probe cannot lose a race against boot.
- `dx_dma` charges a client's pinned tensor buffers against
  `RLIMIT_MEMLOCK` unless it has `CAP_IPC_LOCK`. The 8 MiB default is below
  one YOLOv5s client (15 MiB), so `dxrtd`, `user@608` and the Quadlet set
  256 MiB. The driver logs `RLIMIT_MEMLOCK exceeded` when a client hits it.
- `RuntimeDirectory=dxrt` plus `Environment=DXRT_DYNAMIC_IPC_ENDPOINT=/run/dxrt/ipc.sock`
  fix the daemon's IPC socket at a bind-mountable path. libdxrt's default
  lookup — an abstract `@dxrt_dynamic_ipc.sock` in the host's network
  namespace, then `/tmp/dxrt_dynamic_ipc.sock`, hidden by the unit's
  `PrivateTmp=yes` — is unreachable from a rootless Podman Quadlet in a
  private network namespace; the fixed endpoint is what the Quadlet binds
  in (below) and what host-side `dxrt-cli`/`run_model` need the same
  variable for, via `edge-dxrt-env.sh` (profile.d, shipped by
  `edge-dxm1-runtime`).

## Rootless inference path (`edge-dxm1-quadlet`)

`edge-ctr` (uid 608, the platform's rootless container principal) joins
`dxrt` at image assembly (`EDGE_ACCEL_SUPPLEMENTARY_GROUPS = "dxrt:edge-ctr"`
in `kas/accel/dxm1.yml`, applied by `edge-users.inc`), so a container it
starts can receive `/dev/dxrt0` with `keep-groups`. The Quadlet
`/etc/containers/systemd/users/608/dxm1-inference.container`:

```
[Unit]      After=data.mount   ConditionPathExists=/data/dxm1/bin/run_model
            StartLimitIntervalSec=600  StartLimitBurst=3
[Container] Image=docker.io/library/debian:trixie-slim  AddDevice=/dev/dxrt0
            GroupAdd=keep-groups  PodmanArgs=--pid=host
            Volume=/run/dxrt:/run/dxrt  Volume=/data/dxm1:/dxm1:ro
            WorkingDir=/tmp
            Environment=DXRT_DYNAMIC_IPC_ENDPOINT=/run/dxrt/ipc.sock
            Ulimit=memlock=268435456:268435456
            Exec=/dxm1/bin/run_model -m /dxm1/model/model.dxnn -b
[Service]   Type=oneshot  LimitMEMLOCK=256M  Restart=on-failure  RestartSec=5s
            ExecStartPre=/usr/bin/timeout 60 /bin/sh -c 'until [ -S /run/dxrt/ipc.sock ]; do sleep 1; done'
```

`dxrtd` is a system unit and the Quadlet runs in `edge-ctr`'s user manager,
so `After=`/`Requires=` cannot order one against the other. `dxrtd.service`
is also `Type=simple`: it counts as started when the process is exec'd,
before `/run/dxrt/ipc.sock` exists. The `ExecStartPre` waits up to 60 s for
the socket; `Restart=on-failure` retries a start that still lost the race,
and the start limit ends the retries after three attempts, leaving the unit
`failed` for the smoke suite to report.

`--pid=host` shares the host PID namespace: libdxrt's client liveness
check scans `/proc/*/cmdline` for `dxrtd`, which a private PID namespace
hides. `/run/dxrt` bind-mounted plus the matching
`DXRT_DYNAMIC_IPC_ENDPOINT` complete the reachability fix described above
— together they are what turns the vendor's default (`dxrt service is not
running`, error 264, in a private network + PID namespace) into a working
rootless client.

Payload contract: `/data/dxm1/bin/run_model`, `/data/dxm1/lib/` (runtime
libraries, `LD_LIBRARY_PATH`), `/data/dxm1/model/model.dxnn`. `run_model` and
the libraries must be the `dx-rt` version of the image. The payload
lives on `/data`, off the A/B rootfs, so a model update is not an OS
update. The image stages no payload itself; without one the Quadlet's
condition is unmet and the unit is skipped, not failed.

The linger race that kept `user@608` from starting at boot is fixed at the
platform level (machine id restored before `systemd-userdbd` starts, see
`edge-persistence`); `user@608` comes up unaided on both boards, and with a
payload staged the DX-M1 Quadlet runs unattended at boot the same way the
DRP-AI Quadlet does on RZ/V2L.

## Proprietary content

`dx-rt` is `LICENSE = "Proprietary"` under a customer licence.
The recipes and the kas composition are publishable; an image or bundle
built from them is not. `EDGE_ACCEL_PROPRIETARY = "1"` makes
`edge-image.bbclass` write a `.NOT-REDISTRIBUTABLE` marker beside every
deployed image.

## Checks

The smoke suite (`scripts/dev/edge-checks/`) selects its accelerator module from
`EDGE_ACCEL` in `/etc/buildinfo`, or from the installed stack
(`71-edge-dxm1.rules` for DX-M1) on an image that records none. For DX-M1 it
checks: PCIe endpoint
`1ff4` present with Mem+/BusMaster+, ASPM off, `dx_dma` and `dxrt_driver`
loaded, `/dev/dxrt0` `root:dxrt 0660`, `dxrtd` active as `dxrt`,
`/run/dxrt/ipc.sock` present, `dxrt-cli -s` identifying the device (with
the endpoint passed explicitly — a non-login `sudo` invocation cannot rely
on inherited environment), `edge-ctr` in `dxrt`, and whether the Quadlet
left a trace this boot when a payload is present. Build-side,
`edge_check_modules_signed` (image class) and the `dx-driver` bbappend's
single-MSI check cover module signatures and the `dx_dma.ko` build flag.

## What differs from DRP-AI

DRP-AI is a memory-mapped SoC block driven through `/dev/drpai0` and
`/dev/udmabuf0` with a reserved carveout; the DX-M1 is a PCIe endpoint with
its own LPDDR5 and firmware, reached through one chardev and a daemon. The
integration shape is the same on purpose: a dedicated principal owns the
device, the operator login does not, and inference runs rootless with the
payload on `/data`.

## Vendor layer: one branch, four patches

`meta-deepx-m1` is pinned at commit `c06e5dea` on its `scarthgap` branch,
where the vendor updates its recipes (`dx-driver` 2.7.1, `dx-rt` 3.5.1).
Neither upstream branch is wrynose-compatible on its
own, so kas applies four patches from `kas/patches/meta-deepx-m1/` at
checkout:

- `0001-layer.conf-declare-wrynose-compatibility.patch` —
  `LAYERSERIES_COMPAT` cannot be amended from `local.conf` (bitbake reads
  it right after parsing each `layer.conf` and deletes the variable), so
  the layer itself is patched.
- `0002-recipes-use-UNPACKDIR.patch` — local files and archives are in
  `UNPACKDIR`; the vendor's task functions read them from `WORKDIR`.
- `0003-dx-rt-no-build-isolation.patch` — `dx-rt`'s `do_install` runs pip
  with build isolation, which fetches setuptools from PyPI; bitbake gives
  `do_install` no network. The fix is inside upstream's pip invocation,
  which a bbappend cannot reach.
- `0004-dx-rt-add-Upstream-Status-to-the-Python-build-patch.patch` — oe-core
  refuses a patch without the tag.

Project-side bbappends (`meta-edge-bsp/dynamic-layers/meta-deepx-m1/`,
parsed only when the layer is composed):

- `dx-driver_%.bbappend`: points `S` at the `modules`
  subtree (wrynose `UNPACKDIR` layout), builds with `CONFIG_RPI_BUILD=1` on
  `raspberrypi5` and fails the build if the resulting `dx_dma.ko` lacks the
  single-MSI string, drops the vendor's world-writable `99-dx-dma.rules`,
  and RDEPENDS on the exact `kernel-module-*-${KERNEL_VERSION}` packages
  (the vendor recipe names them without a versionless provider).
- `dx-rt_%.bbappend`: drops the SysV `dxrt-init` script; the daemon is a
  systemd unit here.

## Kernel facts the card depends on

All three were found on hardware and are now asserted at build time by
`do_edge_kernel_policy_assert` for the Pi kernel:

- `CONFIG_PCIE_BRCMSTB=y` — the bridge must exist before userspace.
- `CONFIG_BCM2712_MIP=y` — on BCM2712 the bridges take their MSI domain
  from the external MIP controllers (`msi-parent` in `bcm2712.dtsi`).
  With the MIP driver modular, fw_devlink held the built-in bridge in
  deferred probe until the 10 s timeout, after which it probed with no MSI
  domain and `dx_dma` failed `S-MSI allocation (-ENOTSUPP)`, as did RP1.
  Built in, the bridge probes at 0.5 s and `dx_dma` gets a `MIP-MSI` vector.
- `pcie_aspm=off` in the signed kernel command line (board include): with
  ASPM active the root port lets the endpoint enter a low-power link state
  from which its config space reads back as reset; the driver's link-health
  worker then takes a config-space read that BCM2712 escalates to a fatal
  SError on a ~10 s cadence. Global, so it also covers the RP1 link.

The single-MSI path (`RPi: forcing single MSI mode (brcmstb multi-MSI data
misalignment)`) comes from the vendor driver's `CONFIG_RPI_BUILD`; the
bbappend makes its presence in the built module a build-time check.

## Module signing

`dx_dma.ko` and `dxrt_driver.ko` are out-of-tree modules signed with the
same key as the in-tree ones; `edge_check_modules_signed` in the image
class rejects an unsigned module, and `MODULE_SIG_FORCE=y` would reject it
at load. With `LOCALVERSION_AUTO` off the kernel release is the plain
version number, so the module directory and both modules' vermagic match the
pinned version rather than a git describe of the patched tree.

## Versions

The composition builds `dx-driver` 2.7.1 and `dx-rt` 3.5.1. They need card
firmware 2.7.6 or newer. The firmware is on the card and is not part of the
image.
