# Source-level kernel debugging (JTAG / kgdb) on RZ/V2L

This note records how to run interactive kernel-debug and trace exercises on
the edge image: halting the SoC over JTAG, attaching `gdb-multiarch` to the
running kernel, and using `kgdb` over the serial console. It exists so anyone
can follow a kernel-debug lab on this board without re-discovering why the
hardened image fights an interactive debugger.

## Why a debug profile is needed

The production posture actively breaks interactive debugging, in four ways:

- **Runtime watchdog.** When systemd's runtime watchdog is armed and a core
  is halted at a JTAG breakpoint, PID 1 stops pinging `/dev/watchdog0` and
  the hardware resets the board out from under the session.
- **Lockup detectors.** Halting one Cortex-A55 core stalls its peer; on
  resume the soft-lockup / hung-task detectors fire and the SD/eMMC path
  wedges (I/O timeouts, soft-lockup spew).
- **Sysctl clamps.** `kptr_restrict`, `perf_event_paranoid`, `dmesg_restrict`
  hide the kernel pointers, perf counters, and `dmesg` a debugger needs;
  `sysrq` is off.
- **Kernel build.** KASLR randomises symbol addresses, and reduced/stripped
  DWARF makes source-level stepping and local-variable inspection unreliable.

The debug profile addresses these in two independent layers, both **off by
default** — the production configuration is never altered.

## Layer 1 — runtime debug mode (no rebuild)

`edge-debug-mode` flips the runtime hazards live and reversibly. This is
enough to **halt the board safely** and read kernel state on the stock
image; no kernel rebuild is required.

```sh
sudo edge-debug-mode on        # enter debug mode
sudo edge-debug-mode status    # show current state
sudo edge-debug-mode off       # restore the hardened baseline
```

What `on` changes (and `off` reverts):

| Setting | Baseline | Debug mode | Effect |
|---|---|---|---|
| systemd `RuntimeWatchdogSec` | (armed if enabled) | `0` | a halt cannot reset the board |
| `kernel.watchdog` | `1` | `0` | soft/hard-lockup detectors off |
| `kernel.hung_task_timeout_secs` | `120` | `0` | no hung-task panic/spew on resume |
| `kernel.kptr_restrict` | `2` | `0` | kernel pointers visible to the debugger |
| `kernel.perf_event_paranoid` | `3` | `-1` | unrestricted perf/tracing |
| `kernel.dmesg_restrict` | `1` | `0` | `dmesg` readable |
| `kernel.sysrq` | `0` | `1` | Magic SysRq enabled (incl. `g` → kgdb) |

The relaxations are written as drop-ins (`/etc/sysctl.d/99-edge-debug.conf`,
`/etc/systemd/system.conf.d/20-edge-debug-watchdog.conf`) **and** applied
live, so they survive a reboot until you run `off`. `off` removes the
drop-ins and reapplies the hardened baseline.

`/etc` is read-only on an A/B image with a verity root, so the script cannot
write its drop-ins there. Use the [debug-profile image](#layer-2--debug-profile-image-build-toggle),
which ships them, or an [NFS root](../netboot/rzv2l.md).

`--bootargs` updates the kernel command line for the next boot. It works only
on the legacy boot path, such as a pre-verity image. A verity slot takes its
arguments from the signed FIT and ignores the U-Boot variable:

```sh
sudo edge-debug-mode on --bootargs    # adds: nokaslr maxcpus=1  (reboot to apply)
sudo edge-debug-mode off --bootargs   # strips them again
```

`maxcpus=1` boots a single core — the most reliable way to avoid the
SMP-halt rootfs-wedge described above. `nokaslr` is only meaningful on a
stock (KASLR-on) kernel; see Layer 2.

## Layer 2 — debug-profile image (build toggle)

For the easiest source-level experience, build the kernel with the debug
fragment via the `JTAG=1` make flag (a kas capability overlay that sets
`EDGE_ENABLE_JTAG_DEBUG`; a bare `EDGE_ENABLE_JTAG_DEBUG=1` shell var does **not**
reach bitbake through the kas wrapper):

```sh
make dev JTAG=1
```

This adds `jtag-debug.cfg` to the kernel and pre-places the Layer-1 drop-ins so
the image boots debug-safe. The fragment:

- turns **KASLR off** (`# CONFIG_RANDOMIZE_BASE is not set`) so runtime
  addresses match `vmlinux` symbols 1:1;
- emits un-reduced DWARF, frame pointers and `-Og` so single-stepping and
  locals behave (DWARF version left to the toolchain default; if the BTF
  toggle is also on, its DWARF4 is used);
- ships the in-tree GDB scripts (`lx-ps`, `lx-dmesg`, `lx-symbols`) and the
  complete symbol table (`KALLSYMS_ALL`);
- compiles the **lockup detectors out** entirely;
- builds in **`kgdb` / `kdb`** with the serial-console backend;
- enables Magic SysRq.

For on-target `-dbg` symbol packages (userspace backtraces; ≈3× rootfs,
optional) set `EDGE_DEV_DBG_PKGS = "1"` in `kas/local.yml`'s `local_conf_header`.

The kernel-config items above **cannot** be applied at runtime — they need
this build. The stock dev kernel can still be debugged "KASLR-correct" (read
the runtime KASLR offset and relocate symbols in the debugger); the debug
build just removes that step.

The `vmlinux` with symbols is the build artifact at:

```
build/rzv2l/tmp/work/<machine>/linux-renesas/<version>/build/vmlinux
```

Point the debugger at this file (it is never stripped, regardless of image
packaging).

## Walkthrough A — OpenOCD + gdb-multiarch over JTAG

### Hardware

- **Adapter:** Olimex ARM-USB-TINY-H → ARM-JTAG-20-10 adapter → the carrier's
  10-pin Cortex debug header.
- **Board switch:** `SW1-1 = OFF` on the SMARC module asserts `RZ_DEBUGEN` —
  without it the DAP does not respond.
- **DAP:** Arm CoreSight, TAP id `0x6ba00477` (Cortex-A class).

### Configuration files

The configs are in `docs/dev/jtag/`.

| File | Purpose |
|---|---|
| `rzv2l-openocd.cfg` | Full SMP target (A55×2 + M33 + AXI), GDB servers `:3333`/`:3334`. Use for scan / registers / memory / backtrace |
| `rzv2l-core0.cfg` | **Single-core (a55.0 only)** — required for **breakpoints / single-step** (see below) |
| `rzv2l-scan.cfg` | Passive scan-chain check — reads the DAP IDCODE, no halt/reset |
| `rzv2l.gdb` | gdb-multiarch init for the KASLR-off debug kernel (no offset) |

### Which config — breakpoints need single-core

The stock Renesas RZ target groups both A55s in a `target smp` group. OpenOCD
then mirrors every breakpoint to **all** members, including the unattached
(`defer-examine`) `a55.1` — the insert fails with *"can't add breakpoint:
resource not available"* and the breakpoint dies. So:

- **`rzv2l-openocd.cfg`** (full SMP) — scan, register/CPSR read, memory read,
  backtrace, single-step on the boot core.
- **`rzv2l-core0.cfg`** (a55.0 only, no SMP group) — **hardware breakpoints**.
  Validated: `hbreak ksys_sync` → on the target `taskset -c 0 sync` (pin the
  syscall to the attached core) → fires with the full EL0 syscall backtrace.

### OpenOCD

OpenOCD **0.12.0** or newer carries both the Olimex
interface (`interface/ftdi/olimex-arm-usb-tiny-h.cfg`) and the Renesas target
(`target/renesas_rz_g2.cfg`) on its default search path:

```sh
sudo apt install openocd gdb-multiarch     # Debian and Ubuntu
```

Only the newer `SOC=V2L` target file (`renesas_rz.cfg`, added after 0.12.0)
needs a source-built OpenOCD (`-s <build>/tcl`). The validated path is
`SOC=G2L` on 0.12.0 — RZ/G2L and RZ/V2L share the A55 DAP, CTI, and debug
bases (the config header documents the swap).

### Connect

```sh
# 1. Sanity scan (no halt):
openocd -f interface/ftdi/olimex-arm-usb-tiny-h.cfg -f docs/dev/jtag/rzv2l-scan.cfg
#    expect: r9a07g054l.cpu, IDCODE 0x6ba00477

# 2. Bring up the target + GDB server (leaves :3333 listening):
openocd -f docs/dev/jtag/rzv2l-openocd.cfg -c init -c "targets r9a07g044l.a55.0" -c halt

# 3. Attach gdb-multiarch (KASLR off → no offset):
VM=$(find build/rzv2l/tmp/work -path '*linux-renesas*standard-build/vmlinux' | head -1)
gdb-multiarch "$VM" -x docs/dev/jtag/rzv2l.gdb
(gdb) bt          # symbolized kernel backtrace
```

### Sustained halts

Holding a breakpoint or single-stepping wedges an SD/eMMC rootfs after ~5 s
(`renesas_sdhi` controller timeout — independent of the halted CPU). Brief
sub-second halts (scan, register read, single backtrace) are fine on eMMC. For
sustained halts, two validated options:

- **Pin the eMMC IRQ to the still-running `a55.1`** (lighter; works with
  `rzv2l-core0.cfg`, which leaves a55.1 running Linux). Before halting a55.0:
  ```sh
  grep mmc /proc/interrupts                 # find the SDHI IRQ number N
  echo 2 | sudo tee /proc/irq/N/smp_affinity   # 2 = CPU mask for core 1
  ```
  Validated: a 25 s halt under active eMMC writes then produced zero timeouts.
- **NFS-root** (`make dev JTAG=1 NETBOOT=1`, then `run netboot`) — rootfs off
  eMMC entirely. Most robust for long sessions or when the IRQ can't be repinned.
  See [RZ/V2L netboot](../netboot/rzv2l.md).

Note: a multi-second whole-system halt makes services with their own
`WatchdogSec=` miss their ping; systemd restarts them on resume. Harmless, but
expect a few service restarts after a long halt. (`edge-debug-mode` disables the
*hardware* runtime watchdog, not per-service software watchdogs.)

### Halt strategy: maxcpus=1 vs SMP Linux

Two ways to run the board under JTAG, with different trade-offs (both HW-validated):

**`maxcpus=1` (single Linux core) + `rzv2l-core0.cfg`** — set `maxcpus=1` in the
[netboot arguments](../netboot/rzv2l.md). Cleanest for backtrace / single-step / breakpoints:
- No peer core, so a BPF/ftrace text-poke cannot deadlock. On a BPF-enabled
  image, halting one core of an *SMP* kernel hangs the running core the moment
  it frees a JIT'd program — `kick_all_cpus_sync` IPIs the halted core and never
  returns (`rcu_preempt detected stalls` / `smp_call_function_many_cond`).
  `maxcpus=1` removes the peer entirely. (IRQ-affinity does **not** help here —
  the IPI targets all CPUs regardless.)
- Use `rzv2l-core0.cfg` (declares only `a55.0`). The full-SMP `rzv2l-openocd.cfg`
  keeps polling the parked `a55.1` and spams `abort occurred - dscr=...`.
- A halt freezes the **whole board, serial console included** — there is no other
  core to run it. This is expected; the console wakes the instant you resume.
  Drive everything from gdb: `continue` (Ctrl-C to re-halt) or `detach` to free it.
- Sustained halts still wedge the eMMC (the lone core can't service the SDHI IRQ
  while halted) — NFS-root for long held breakpoints.

**SMP Linux (both cores) + `rzv2l-core0.cfg` + eMMC IRQ pinned to `a55.1`** —
keeps the console and a peer core live while `a55.0` is halted, and the IRQ pin
lets sustained halts run without wedging eMMC. The cost: a text-poke on `a55.1`
(BPF free, ftrace toggle) can RCU-stall against the halted `a55.0` as above.

### lx-ps / lx-dmesg / lx-symbols

The JTAG build generates `scripts/gdb/linux/constants.py` (`oe_runmake
scripts_gdb`). Source the build-dir `vmlinux-gdb.py` after connecting:

```sh
find build/rzv2l/tmp/work -path '*standard-build/vmlinux-gdb.py'   # locate it
```
```
(gdb) source <that path>
(gdb) lx-ps
```

When finished, run `sudo edge-debug-mode off` if you turned it on, and reboot.

## Walkthrough B — kgdb over the serial console

`kgdb` is built into the debug-profile kernel; on the stock kernel enable it
at runtime via the boot args. It shares the primary serial console
(`ttySC0`, 115200).

1. Tell the kernel which port carries kgdb. For the next boot:

   ```sh
   sudo fw_setenv EXTRA_KERNEL_ARGS "$(fw_printenv -n EXTRA_KERNEL_ARGS) kgdboc=ttySC0,115200"
   sudo reboot
   ```

   This works on the legacy boot path only. On a verity slot, set
   `kgdboc=ttySC0,115200` in the [netboot arguments](../netboot/rzv2l.md).
   Add `kgdbwait` to break at boot before the console comes up.

2. Drop into the debugger. With Magic SysRq enabled (`edge-debug-mode on`):

   ```sh
   echo g | sudo tee /proc/sysrq-trigger      # enter kgdb/kdb
   ```

3. From a second host on the same serial line, attach `gdb-multiarch` to the
   port and `target remote /dev/ttyUSB0`, then `bt` / `continue`.

Because kgdb and the login console share `ttySC0`, the console is
unavailable while the debugger is attached.

## Other debug facilities already present

The dev image already ships the tracing/profiling surface (ftrace, kprobes,
uprobes, perf, eBPF, LTTng) via the observability kernel fragment and the dev
tool buckets, plus `bpftool`. `edge-debug-mode on` lifts the
`perf_event_paranoid` and `kptr_restrict` clamps those tools need. No separate
step is required for ftrace/perf/eBPF labs beyond entering debug mode.

**BTF / CO-RE.** Gated by its own toggle, **off by default** — kernel BTF
needs un-reduced DWARF and embeds per-module `.BTF` in `/lib/modules`, which
grows the image and OTA bundle noticeably. Enable it only for libbpf/CO-RE
labs, independently of JTAG:

```sh
make dev BPF=1                          # adds kernel BTF + bpftool
```

Then confirm after boot:

```sh
ls -l /sys/kernel/btf/vmlinux
bpftool btf dump file /sys/kernel/btf/vmlinux format c | head
bpftool btf dump file /sys/kernel/btf/vmlinux format c > vmlinux.h   # for libbpf
```

This cannot be enabled at runtime. Keep it off for DRP-AI/edge-AI builds.

## Toggle summary

The debug capabilities are independent build flags, all off by default, so a
plain `make dev` stays lean. They compose: `make dev JTAG=1 BPF=1`.

| Flag | Sets | Enables | OTA size impact |
|---|---|---|---|
| `JTAG=1` | `EDGE_ENABLE_JTAG_DEBUG` | KASLR off, un-reduced DWARF, `-Og`, kgdb, lockup detectors out; boots debug-safe | low — debug DWARF stays in the build-tree `vmlinux`, stripped from the image |
| `BPF=1` | `EDGE_ENABLE_BTF_CORE_DEV` | kernel BTF (`/sys/kernel/btf/vmlinux`) + `bpftool` | **high** — module BTF ships in `/lib/modules` |
| `EDGE_DEV_DBG_PKGS = "1"` (local.yml) | — | on-target `-dbg` symbol packages | **high** — ≈3× rootfs |

The `JTAG=1`/`BPF=1` flags are kas capability overlays (`kas/jtag-debug.yml`,
`kas/bpf-labs.yml`) that inject the toggle into `local.conf`. A bare
`EDGE_ENABLE_*=1` shell variable does not survive the kas/bitbake env filter.

Runtime debug mode (`edge-debug-mode on`) is orthogonal and needs no rebuild.

## Safety and reverting

- `edge-debug-mode off` is always the clean exit; a plain reboot does **not**
  revert (the drop-ins persist by design) — run `off` to re-harden.
- Debug mode lowers the security posture (visible kernel pointers, SysRq,
  unrestricted perf). Use it only on a bench/dev board, never a fielded unit.
- SELinux is permissive on the dev EVK, so the script's `/etc` writes and
  `fw_setenv` only log AVCs. Under enforcing, the env-write and
  daemon-reexec paths would need policy.
