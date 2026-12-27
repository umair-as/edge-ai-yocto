# dm-verity rootfs settings shared by every boot-chain family (ADR-0008).
# Each family's class builds the boot payload that carries the verity table;
# the table's inputs are defined once, here.

IMAGE_FSTYPES:append = " verity"
IMAGE_FEATURES:append = " read-only-rootfs"

# Small images default to 1 KiB ext4 blocks, below dm-verity's logical block size.
EXTRA_IMAGECMD:append:ext4 = " -b ${VERITY_BLOCK_SIZE}"

do_image_verity[depends] += "e2fsprogs-native:do_populate_sysroot"
do_image_verity[prefuncs] += "edge_check_verity_block_size"

python edge_check_verity_block_size() {
    import os
    import subprocess

    image = d.getVar("VERITY_INPUT_IMAGE")
    expected = d.getVar("VERITY_BLOCK_SIZE")
    header = subprocess.check_output(
        ["dumpe2fs", "-h", image], text=True, env=dict(os.environ, LC_ALL="C"))
    for line in header.splitlines():
        if line.startswith("Block size:"):
            actual = line.split(":", 1)[1].strip()
            if actual != expected:
                bb.fatal("%s: ext4 block size %s does not match VERITY_BLOCK_SIZE %s" %
                         (image, actual, expected))
            return
    bb.fatal("Cannot determine ext4 block size for %s" % image)
}

# Stable per-image salt preserves reproducibility while avoiding the shared
# class default. The root hash still changes whenever rootfs content changes.
VERITY_SALT = "${@__import__('hashlib').sha256(('%s:%s:%s' % (d.getVar('PN'), d.getVar('MACHINE'), d.getVar('DISTRO'))).encode()).hexdigest()}"

# Kernel arguments after the verity table in the slot command line. Boards
# append their console and bus arguments in the board include.
EDGE_VERITY_KERNEL_ARGS ?= "earlycon security=selinux hash_pointers=always hardened_usercopy=1 kfence.sample_interval=100 proc_mem.force_override=never init_on_alloc=1 init_on_free=1 slab_nomerge page_alloc.shuffle=1 randomize_kstack_offset=on vsyscall=none"
# Root cannot change the running kernel on prod. Dev stays open for kgdb, JTAG
# and tracing.
EDGE_VERITY_KERNEL_ARGS:append:prod = " lockdown=integrity"
