inherit kernel
require recipes-kernel/linux/linux-yocto.inc

SUMMARY     = "Mainline stable Linux 6.18 for the Raspberry Pi 5"
DESCRIPTION = "kernel.org linux-6.18.y pinned to a released tag, built from the \
arm64 defconfig plus the edge-ai kernel policy fragments, with the BCM2712 \
enablement patches mainline lacks (firmware RTC, AVS thermal zone, ramoops, RNG)."
HOMEPAGE    = "https://www.kernel.org/"
SECTION     = "kernel"
LICENSE     = "GPL-2.0-with-Linux-syscall-note"
BUGTRACKER  = "https://bugzilla.kernel.org/"
LIC_FILES_CHKSUM = "file://COPYING;md5=6bc538ed5bd9a7fc9398086aedcd7e46"

# CVE identity. kernel.bbclass defaults CVE_PRODUCT to "linux_kernel
# linux:linux"; the second token over-matches unrelated NVD products. PV's
# "+git" suffix breaks version-range comparison, so the clean release goes in.
CVE_PRODUCT = "linux_kernel"
CVE_VERSION = "${LINUX_VERSION}"
RECIPE_NO_UPDATE_REASON = "Pinned to a linux-6.18.y tag; bump SRCREV_machine and LINUX_VERSION together"

COMPATIBLE_MACHINE = "^raspberrypi5$"

LINUX_VERSION = "6.18.70"
LINUX_VERSION_EXTENSION = ""
PV = "${LINUX_VERSION}+git"

KBRANCH = "linux-6.18.y"
KMETA = "kernel-meta"
# v6.18.70
SRCREV_machine = "faea3d7bf80f735e5d82e7aff9702cf9001fdb07"
# yocto-kernel-cache yocto-6.18.
SRCREV_meta = "a14d65380334342cbf01ce4760fbad03569a85a3"
SRCREV_FORMAT = "machine_meta"

# meta-virtualization's linux-%.bbappend would merge its kernel-cache container
# features (docker, lxc, vswitch, criu, ...) after the policy fragments and
# re-enable the legacy x_tables engine and IPVLAN. Opted out: the container
# runtime's options come from containers-cgroups.cfg and container-storage-net.cfg.
SKIP_META_VIRT_KERNEL_INCLUDE = "1"
META_VIRT_KERNEL_CHECK_WARNING_INHIBIT = "1"

SRC_URI = " \
    git://git.kernel.org/pub/scm/linux/kernel/git/stable/linux.git;name=machine;branch=${KBRANCH};protocol=https \
    git://git.yoctoproject.org/yocto-kernel-cache;type=kmeta;name=meta;branch=yocto-6.18;destsuffix=${KMETA};protocol=https \
"

# arm64 defconfig as the base; the policy and board fragments are merged on
# top by do_kernel_configme.
KCONFIG_MODE = "--alldefconfig"
KBUILD_DEFCONFIG = "defconfig"

# Platform floor: fragments, the resolved-.config assertion, dev toggles.
require ${EDGE_BSP_LAYERDIR}/recipes-kernel/linux/edge-kernel-policy.inc

# Board content; each patch header and fragment states its source and reason.
# Patches: firmware RTC, AVS thermal zone, ramoops, RNG200, Arm PMU, RP1 PWM +
# pwm-fan cooling, RP1 SPI0 + SLB9672 TPM, mmc aliases (SD card stays mmc0
# ahead of the Wi-Fi SDIO host), BCM2712 power domain for the V3D GPU, watchdog
# timeouts above the 16 s hardware maximum (written modulo 16 s without the
# clamp), failed PCIe reads returned as all ones instead of a fatal SError.
SRC_URI:append = " \
    file://patches/0001-rtc-rtc-rpi-add-simple-RTC-driver-for-Raspberry-Pi.patch \
    file://patches/0002-arm64-dts-broadcom-bcm2712-add-rpi-rtc-node.patch \
    file://patches/0003-arm64-dts-broadcom-bcm2712-add-avs-thermal-zone.patch \
    file://patches/0004-arm64-dts-broadcom-bcm2712-rpi-5-b-add-ramoops-reserved-memory.patch \
    file://patches/0005-arm64-dts-broadcom-bcm2712-add-rng200-node.patch \
    file://patches/0007-arm64-dts-broadcom-bcm2712-add-arm-PMU.patch \
    file://patches/0008-pwm-rp1-add-RP1-PWM-controller-driver.patch \
    file://patches/0010-arm64-dts-broadcom-rpi-5-add-RP1-PWM-node.patch \
    file://patches/0011-arm64-dts-broadcom-bcm2712-rpi-5-b-add-fan-cooling.patch \
    file://patches/0012-arm64-dts-broadcom-rp1-add-spi-controller.patch \
    file://patches/0013-arm64-dts-broadcom-bcm2712-rpi-5-b-add-spi0-interface.patch \
    file://patches/0014-arm64-dts-broadcom-bcm2712-rpi-5-b-add-SLB9672-TPM.patch \
    file://patches/0015-arm64-dts-broadcom-bcm2712-rpi-5-b-add-mmc-aliases.patch \
    file://patches/0016-pmdomain-bcm-bcm2835-power-Prepare-to-support-BCM271.patch \
    file://patches/0017-mfd-bcm2835-pm-Introduce-SoC-specific-type-identifie.patch \
    file://patches/0018-mfd-bcm2835-pm-Add-BCM2712-PM-device-support.patch \
    file://patches/0019-watchdog-bcm2835-Clamp-timeouts-to-the-h-w-max.patch \
    file://patches/0020-PCI-brcmstb-set-BCM7712-2712-specific-AXI-bridge-han.patch \
    file://cfg/boot-devices-rpi5.cfg \
    file://cfg/pcie-rpi5.cfg \
    file://cfg/rng-rpi5.cfg \
    file://cfg/thermal-rpi5.cfg \
    file://cfg/rtc-rpi.cfg \
    file://cfg/localversion-rpi5.cfg \
    file://cfg/wireless-rpi5.cfg \
    file://cfg/fan-rpi5.cfg \
    file://cfg/tpm-rpi5.cfg \
    file://cfg/watchdog-rpi5.cfg \
    file://cfg/xtables-legacy-off.cfg \
    file://cfg/9p-off.cfg \
"

# VCIO mailbox userspace char device (/dev/vcio): backport of the Raspberry Pi
# downstream driver. Mainline has the kernel-internal firmware mailbox
# (BCM2835_MBOX, via rtc-rpi.cfg) but not this userspace ABI, which vcgencmd and
# the full rpi-eeprom-update status path need. Default on; EDGE_ENABLE_VCIO = "0"
# drops it (and the RPi userland tools that depend on it) for a lean image.
EDGE_ENABLE_VCIO ?= "1"
SRC_URI:append = "${@' file://patches/0006-drivers-char-broadcom-add-vcio-mailbox-userspace-driver.patch file://cfg/vcio-rpi.cfg' if d.getVar('EDGE_ENABLE_VCIO') == '1' else ''}"

# fprobe (BPF kprobe_multi links, tracefs fprobe events) with the BTF lab
# fragment. 6.18 builds it on DYNAMIC_FTRACE_WITH_ARGS; the 6.12 RZ/V2L kernel
# needs DYNAMIC_FTRACE_WITH_REGS, which arm64 lacks, so it is not in the shared
# btf-core-dev.cfg.
SRC_URI:append = "${@' file://cfg/fprobe-dev.cfg' if d.getVar('EDGE_ENABLE_BTF_CORE_DEV') == '1' else ''}"
EDGE_KERNEL_POLICY_EXTRA_CONFIG:append = "${@' CONFIG_FPROBE=y CONFIG_FPROBE_EVENTS=y' if d.getVar('EDGE_ENABLE_BTF_CORE_DEV') == '1' else ''}"

# Asserted with the platform symbols: a modular SD host, PCIe bridge, MSI
# parent or RNG is a green build whose root device, network, accelerator or
# entropy appears too late. A fan or TPM driver dropped by an unmet
# dependency is a green build with an uncontrolled fan or no TPM.
EDGE_KERNEL_POLICY_EXTRA_CONFIG = " \
    CONFIG_MMC_SDHCI_BRCMSTB=y \
    CONFIG_PCIE_BRCMSTB=y \
    CONFIG_BCM2712_MIP=y \
    CONFIG_HW_RANDOM_IPROC_RNG200=y \
    CONFIG_PWM_RASPBERRYPI_RP1=m \
    CONFIG_SENSORS_PWM_FAN=m \
    CONFIG_TCG_TIS_SPI=m \
    CONFIG_SPI_DW_MMIO=m \
    CONFIG_BCM2835_WDT=y \
    CONFIG_WATCHDOG_OPEN_TIMEOUT=300 \
"

# FIT trust anchor. U-Boot on this board takes its control FDT from the
# firmware, which loads the board DTB this recipe deploys, so the FIT public
# key goes into that DTB here. fdt_add_pubkey writes the same
# /signature/key-<name> node mkimage -K does, from the certificate alone.
# edge_check_fit_anchor (edge-ab-uboot-fit.bbclass) verifies the deployed file
# before the image is assembled.
DEPENDS += "u-boot-tools-native"
UBOOT_FDT_ADD_PUBKEY ?= "${STAGING_BINDIR_NATIVE}/fdt_add_pubkey"

do_deploy[depends] += "${@'kernel-signing-keys-native:do_compile' if d.getVar('FIT_GENERATE_KEYS') == '1' else ''}"
inherit edge-fit-checksums
do_deploy[file-checksums] += "${@edge_fit_checksum(d, '.crt') if d.getVar('UBOOT_SIGN_ENABLE') == '1' else ''}"

do_deploy:append() {
    if [ "${UBOOT_SIGN_ENABLE}" != "1" ]; then
        bbnote "UBOOT_SIGN_ENABLE is not 1; no FIT key injected into the board DTB."
        return 0
    fi
    [ -n "${EDGE_FIT_PUBKEY_DTB}" ] || bbfatal "EDGE_FIT_PUBKEY_DTB is empty; set it in conf/machine/include/edge-board-${MACHINE}.inc"
    deployDir="${DEPLOYDIR}"
    if [ -n "${KERNEL_DEPLOYSUBDIR}" ]; then
        deployDir="${DEPLOYDIR}/${KERNEL_DEPLOYSUBDIR}"
    fi
    dtb="${deployDir}/${EDGE_FIT_PUBKEY_DTB}"
    [ -f "$dtb" ] || bbfatal "FIT anchor DTB ${EDGE_FIT_PUBKEY_DTB} is not among this kernel's deployed DTBs (KERNEL_DEVICETREE = ${KERNEL_DEVICETREE})"
    cert="${UBOOT_SIGN_KEYDIR}/${UBOOT_SIGN_KEYNAME}.crt"
    [ -f "$cert" ] || bbfatal "FIT signing certificate not found: $cert"
    [ -x "${UBOOT_FDT_ADD_PUBKEY}" ] || bbfatal "fdt_add_pubkey not found at ${UBOOT_FDT_ADD_PUBKEY}; the u-boot-tools bbappend installs it"
    ${UBOOT_FDT_ADD_PUBKEY} \
        -a "${FIT_HASH_ALG},${FIT_SIGN_ALG}" \
        -k "${UBOOT_SIGN_KEYDIR}" \
        -n "${UBOOT_SIGN_KEYNAME}" \
        -r conf \
        "$dtb"
    bbnote "FIT public key ${UBOOT_SIGN_KEYNAME} (${FIT_HASH_ALG},${FIT_SIGN_ALG}) injected into ${EDGE_FIT_PUBKEY_DTB}"
}
