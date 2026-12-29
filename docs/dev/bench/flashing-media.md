# Flashing and updating a board

| Board | First installation | Boot details |
|---|---|---|
| Renesas RZ/V2L | [microSD](#two-ways-to-write) or [eMMC](../emmc/rzv2l.md) | [RZ/V2L boot chain](../bootchain/rzv2l.md) |
| Raspberry Pi 5 | [microSD in a host card reader](#raspberry-pi-5) | [Pi firmware and U-Boot](../bootchain/raspberrypi5.md) |
| Arduino VENTUNO Q | [eMMC via USB EDL](../emmc/ventuno-q.md#prerequisites) | [Verify the boot and recover a slot](../emmc/ventuno-q.md#verification-on-the-board) |

For a working A/B installation, use [RAUC on RZ/V2L or Pi](../ota/README.md)
or [RAUC on VENTUNO Q](../emmc/ventuno-q.md#updates). A full install replaces
user data. The VENTUNO Q OS installer preserves the Qualcomm firmware.
Keep its factory GPT and ESP backups. The SD commands below do not apply to it.

## Raspberry Pi 5

Build with `make dev BOARD=raspberrypi5`. Both the board and machine names
are `raspberrypi5`. The dev image is
`build/raspberrypi5/tmp/deploy/images/raspberrypi5/edge-image-dev-raspberrypi5.rootfs.wic.zst`.
Use the full write below if the card previously booted another board.
When the write finishes, eject the card and insert it with the Pi powered off.

## Two ways to write

For RZ/V2L microSD use `rzv2l` for `<board>` and `smarc-rzv2l` for `<machine>`.
Replace both placeholders and the device name before running a command.
Identify the target with `lsblk` first — it is the whole disk (`/dev/sdX`),
never a partition, and never the host's own disks.

Fast path — sparse-aware, for a blank or same-board card:

```bash
sudo bmaptool copy \
  build/<board>/tmp/deploy/images/<machine>/edge-image-dev-<machine>.rootfs.wic.zst \
  /dev/sdX
```

Full write — for a card previously used on a different board:

```bash
zstdcat build/<board>/tmp/deploy/images/<machine>/edge-image-dev-<machine>.rootfs.wic.zst \
  | sudo dd of=/dev/sdX bs=4M conv=fsync status=progress
```

## RZ/V2L: writing the microSD in the board

The card does not have to leave the board. A QSPI-booted U-Boot exports the module
microSD over the USB OTG port as a mass-storage disk:

1. Host: install the udev rule below, so the desktop does not mount the disk. `ums` has no
   read-only mode.

   ```
   # /etc/udev/rules.d/99-edge-uboot-ums-ignore.rules
   SUBSYSTEM=="block", ENV{ID_VENDOR_ID}=="0000", ENV{ID_MODEL_ID}=="0000", ENV{UDISKS_IGNORE}="1", ENV{UDISKS_AUTO}="0"
   ```

   Then `sudo udevadm control --reload`; delete the file and reload to undo.
2. Board powered off: SW11 `OFF, OFF, OFF, ON` (QSPI), SW1-2 ON (microSD on SDHI0).
3. Stop autoboot ([serial console](serial-console.md) `stop-autoboot`, started before
   power-on), then `ums 0 mmc 0`.
4. Host: the new `UMS disk 0` (USB ID `0000:0000`) is the card. Write it with either
   method above, then Ctrl-C on the U-Boot console.
5. Power off, SW11 to eSD `ON, ON, OFF, ON`, power on.

With SW1-2 OFF the same `ums 0 mmc 0` exports the eMMC user area instead
([eMMC provisioning](../emmc/rzv2l.md)).

## After first boot

Check `/etc/buildinfo`, `rauc status` and `systemctl --failed` on the board.
For an SSH-accessible lab board, set `board` to its hostname and run from
the checkout. The smoke suite starts temporary containers and deliberately
triggers a userspace core dump on dev.

```bash
scripts/dev/edge-checks/build.sh verity | ssh devel@"$board" bash -s
scripts/dev/edge-checks/build.sh smoke | ssh devel@"$board" bash -s
```

## Why a reused card needs the full write

The U-Boot environment lives in a raw area of the medium at
`EDGE_UBOOT_ENV_OFFSET` (`0x1F0000`, set per board in
`conf/machine/include/edge-board-<machine>.inc`) — raw bytes before the first
partition, not a file on any filesystem. `bmaptool copy` writes only the blocks
the `.bmap` marks as data (the GPT and the used blocks inside partitions), so it
leaves that pre-partition area untouched. A card previously written for another
board keeps that board's saved env there, and U-Boot prefers a CRC-valid saved
env over its compiled-in default — so the freshly flashed board runs the other
board's boot script.

Symptom: the board loops in U-Boot before Linux, running a boot script written for
another board. For example, a Pi 5 card that last held an RZ/V2L image runs that
env's `ext4load mmc 0:1` against its FAT boot partition, prints
`Can't set block device` and `[RAUC] verified slot FIT load/boot failed`, and
resets.

A full `dd` write covers the whole image, including the zeroed pre-partition
gap, so it overwrites any stale env. U-Boot then finds no valid saved env and
uses the board's own compiled-in default, which seeds the right env on first
boot. Equivalently, zero the env region before a
`bmaptool` copy:

```bash
sudo dd if=/dev/zero of=/dev/sdX bs=1M count=8 conv=fsync
```

This is safe in this repo because the env is a raw region, not a labelled
filesystem. (A project that stores the env as a file on a vfat partition deletes
that file instead, and must not zero the partition — a different remedy for the
same cause.)

## Rule

Blank or same-board card: `bmaptool` (fast). Card repurposed from another
board: full `dd`, or zero the first 8 MiB first. Every board in this repo keeps
its U-Boot env at the same raw offset, so this applies to any board added later.
