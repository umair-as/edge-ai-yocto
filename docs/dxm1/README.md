# DEEPX DX-M1 on EDGE AI OS

The DX-M1 is a PCIe M.2 NPU. On EDGE AI OS it is the Raspberry Pi 5's
accelerator, composed by the machine fragment the way the RZ/V2L composes
DRP-AI: `make dev BOARD=raspberrypi5` builds it in, there is no separate
toggle. This set records what is in the tree and what is hardware-validated
(2026-09-16), including rootless inference through the shipped Quadlet;
model compilation is not covered — the sample model used for validation is
a pre-compiled artifact from the vendor's DX-Stream sample tarball.

- [`README.md`](README.md) — this page: at a glance, architecture, proof, status.
- [`port-notes.md`](port-notes.md) — composing the vendor layer on wrynose and
  the kernel facts the card depends on.
- [`integration-notes.md`](integration-notes.md) — service identity, device
  policy, the rootless inference Quadlet, the payload contract.

## At a glance

| | |
|---|---|
| Board | Raspberry Pi 5, DX-M1 in the M.2 slot (PCIe Gen2 x1 to the BCM2712 root port `0001:00:00.0`) |
| Vendor layer | `meta-deepx-m1` at `c06e5dea` (scarthgap branch), four wrynose patches under `kas/patches/meta-deepx-m1/` |
| Composition | `kas/accel/dxm1.yml`, included by `kas/machines/raspberrypi5.yml`; `EDGE_ACCEL = "dxm1"` |
| Kernel side | `dx_dma` (PCIe, single-MSI path for the brcmstb root port) and `dxrt_driver` (chardev) out-of-tree modules, signed like every other module |
| Userspace | `dx-rt` 3.5.1: `libdxrt`, `dxrtd`, `dxrt-cli`, `run_model` |
| Identity | system user and group `dxrt` (uid/gid 609); `/dev/dxrt0` is `root:dxrt 0660` |
| Rootless path | `edge-ctr` (uid 608) is in `dxrt`; the `dxm1-inference` Quadlet passes `/dev/dxrt0` into a container with `keep-groups`, `--pid=host`, and a bind-mounted `/run/dxrt` for the daemon's IPC socket |
| Licence | `dx-rt` is `Proprietary`, `dx-driver` is GPL-2.0; an image that carries `dx-rt` gets a `NOT-REDISTRIBUTABLE` marker beside it (bundles built from it inherit the restriction, unmarked) |
| Card firmware | on the card, not in the image; `dx-rt` 3.5.1 refuses inference on firmware older than 2.7.6 |

## Architecture — how the pieces fit

```
kas/machines/raspberrypi5.yml ─includes─▶ kas/accel/dxm1.yml
                                             │ EDGE_ACCEL=dxm1, EDGE_ACCEL_PROPRIETARY=1,
                                             │ EDGE_ACCEL_SUPPLEMENTARY_GROUPS=dxrt:edge-ctr
                                             ▼
edge-image.bbclass ─▶ packagegroup-edge-accel-dxm1
                        ├─ dx-driver        (vendor; bbappend: CONFIG_RPI_BUILD, vendor 0666 rule dropped)
                        ├─ dx-rt            (vendor; bbappend: SysV dxrt-init dropped)
                        ├─ edge-dxm1-runtime (dxrt user/group, 71-edge-dxm1.rules, hardened dxrtd.service)
                        └─ edge-dxm1-quadlet (/etc/containers/systemd/users/608/dxm1-inference.container)
```

Boot order on the board: the built-in PCIe bridge and its MIP MSI parent
probe at 0.5 s, the endpoint `1ff4:0000` is enumerated, udev loads
`dx_dma` by PCI modalias (no forced early load), `dxrt_driver` creates
`/dev/dxrt0`, `71-edge-dxm1.rules` sets `root:dxrt 0660`, and the
`dev-dxrt0.device` unit starts `dxrtd` as `dxrt`.

## Proof it is the accelerator

The captures below are from `dx-driver` 2.6.0, `dx-rt` 3.4.1 and firmware 2.7.4.
The current versions are not yet validated on an EDGE AI OS image.

From the Raspberry Pi 5, image `20260915122250` and later (2026-09-15):

```
dx_dma_pcie 0001:01:00.0: RPi: forcing single MSI mode (brcmstb multi-MSI data misalignment)
dx_dma_pcie 0001:01:00.0: S-MSI allocation Success (1V, IRQ 152)
dx_dma_pcie 0001:01:00.0: [dx_dma_pcie_probe] Probe Done!!
dxrt_driver_cdev_init: 1 devices
152: ... MIP-MSI-PCI-MSI-0001:01:00.0   0 Edge      dx-dma_0        # /proc/interrupts
```

`dxrt-cli -s`, as root and as `edge-ctr`:

```
 * Device 0: M1, Accelerator type
 * RT Driver version   : v2.6.0
 * PCIe Driver version : v2.5.0
 * FW version          : v2.7.4
 * Memory : LPDDR5 5600 Mbps, 3.92GiB
 * Board  : M.2, Rev 1.0
 * PCIe   : Gen2 X1 [01:00:00]
NPU 0..2: voltage 750 mV, clock 1000 MHz, temperature 52'C
```

`dxrtd` runs as uid 609 (`/proc/<pid>/status`), `/dev/dxrt0` is
`crw-rw---- root dxrt`, and `id edge-ctr` lists `dxrt`. The smoke test's
accelerator module (`scripts/dev/edge-checks/`, selected by the
composed accelerator in `/etc/buildinfo`) checks each of these.

From the same board, image `20260916084924`, the shipped
`dxm1-inference` Quadlet running unattended at boot as `edge-ctr`:

```
=============================================
* Benchmark Result (30 inputs)
  - FPS : 271.88
=============================================
```

with `run_model` reaching `dxrtd` from inside the container's private
network namespace via a bind-mounted socket and a shared host PID
namespace — see [`integration-notes.md`](integration-notes.md) for the
mechanism.

## Manual profiling

Capture matched idle/contention timings and summarize them offline with the
standalone [DX-M1 profiling workflow](../dev/dxm1-profiling.md).

## Status

Proven on hardware: enumeration, MSI, driver probe, device node policy,
daemon identity, device identification from the rootless principal, and
rootless inference through the shipped Quadlet, unattended at boot.

Not covered: no model has been compiled for the DX-M1 on this platform —
validation uses the pre-compiled sample model from DEEPX's DX-Stream
tarball, and `run_model`'s own benchmark mode (synthetic input) rather than
a real inference pipeline, so the FPS above is NPU throughput, not an
end-to-end pipeline measurement.
