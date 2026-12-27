# Cross-cutting image policy for every edge-* image tier.
#
# Floor that holds true regardless of storage layout. A/B-slot semantics
# (shared /boot, EDGE_BOOT_* contract, OTA-backend parse gate) live in
# edge-ab-image.bbclass which inherits this. See ADR-0005.

inherit core-image
# edge-rootfs writes /etc/buildinfo at do_rootfs postprocess so every
# image carries an identity manifest. Lives in meta-edge-distro/classes/
# (distro-owned, not BSP-owned).
inherit edge-rootfs
# Labels the rootfs via setfiles at image-time and drops /.autorelabel
# for first-boot fallback. Self-gates on DISTRO_FEATURES contains
# "selinux"; no-op on distros without it.
inherit selinux-image

# A verity root cannot fall back to first-boot relabelling: changing xattrs or
# deleting /.autorelabel would invalidate the Merkle tree. Override the
# upstream helper so image-time labelling is mandatory and no package-provided
# fallback marker reaches do_image_verity.
selinux_set_labels() {
    if [ -f ${IMAGE_ROOTFS}/${sysconfdir}/selinux/config ]; then
        pol_type=$(sed -n -e "s&^SELINUXTYPE[[:space:]]*=[[:space:]]*\([0-9A-Za-z_]\+\)&\1&p" \
            ${IMAGE_ROOTFS}/${sysconfdir}/selinux/config)
        # setfiles validates contexts against the build host's loaded policy
        # whenever one exists, so a host running SELinux rejects target types
        # absent from its own policy (refpolicy's mdadm_runtime_t, l2tpd_runtime_t
        # against Fedora's targeted policy) while a host without SELinux loaded
        # skips validation entirely and passes. -c pins validation to the target
        # policy, making the result independent of the build host.
        pol_bin=$(ls ${IMAGE_ROOTFS}/${sysconfdir}/selinux/${pol_type}/policy/policy.* \
            2>/dev/null | sort -V | tail -1)
        if [ -z "$pol_bin" ]; then
            bbfatal "No SELinux policy binary under ${sysconfdir}/selinux/${pol_type}/policy/"
        fi
        if ! setfiles -m -r ${IMAGE_ROOTFS} -c "$pol_bin" \
            ${IMAGE_ROOTFS}/${sysconfdir}/selinux/${pol_type}/contexts/files/file_contexts \
            ${IMAGE_ROOTFS}; then
            bbfatal "SELinux image-time labelling failed; dm-verity forbids first-boot relabelling"
        fi
        rm -f ${IMAGE_ROOTFS}/.autorelabel
    fi
}

# Custom WICVARS appends live in conf/machine/include/edge-board-<MACHINE>.inc,
# alongside the variables they expose (e.g. RZ/V2L's FIP_WIC_OFFSET).
# WIC only expands ${VAR} inside .wks files for variables listed in WICVARS;
# the oe-core default list (image_types_wic.bbclass) covers the universal
# set, anything board-specific is added in the board include.

# Common IMAGE_FEATURES for every edge tier.
#   splash             — psplash, branded via meta-edge-distro/recipes-core/psplash
#   ssh-server-openssh — operator access
#   package-management — package queries on immutable dev/base images
#                        (removed by edge-profile-prod.inc)
#   weston             — Wayland compositor (gated by EDGE_ENABLE_DISPLAY)
IMAGE_FEATURES += " \
    splash \
    ssh-server-openssh \
    package-management \
"
IMAGE_FEATURES += "${@bb.utils.contains('EDGE_ENABLE_DISPLAY', '1', 'weston', '', d)}"
# Login policy: edge-users.inc and edge-sudoers. empty-root-password,
# allow-empty-password, allow-root-login and serial-autologin-root are not
# set: each one gives an unauthenticated root path on a shipped device.

IMAGE_LINGUAS = "en-us"

# Hard-assign IMAGE_FSTYPES (not ?=). oe-core's bitbake.conf claims the
# variable with `?= "tar.zst"` before this file is processed; a weak
# default here loses the race and no WIC gets emitted.
#
# wic.zst over wic.bz2/wic.gz: zstd compresses ~3x faster than gzip and
# ~6x faster than bzip2 at a better ratio than gzip; bmaptool reads it
# natively.
IMAGE_FSTYPES = "wic.zst wic.bmap ext4 tar.gz"

# meta-renesas's rz-common.inc does
#   IMAGE_FSTYPES:append = " tar.gz tar.bz2 ext4 wic.gz wic.bmap"
# Late-binding :append wins over the = above; without this :remove
# wic.gz and tar.bz2 are built unnecessarily.
IMAGE_FSTYPES:remove = "wic.gz tar.bz2"

# WIC's imager-level update_fstab() appends one /dev/mmcblk0pN line per WKS
# partition to /etc/fstab even when partitions carry --no-fstab-update (that
# flag is per-partition install-time, not merge-time). systemd-fstab-generator
# then fails on the duplicates with "already exists. Duplicate entry in
# '/etc/fstab'?". The CLI flag is what skips update_fstab() entirely.
WIC_CREATE_EXTRA_ARGS:append = " --no-fstab-update"

# Common runtime — universal across every edge image tier. The full list
# (edge-banner, edge-systemd-presets, slot udev, persistence, hardening)
# lives in packagegroup-edge-base; the OTA backend's packages come from
# the distro's edge-ota-${EDGE_OTA_BACKEND}.inc.
CORE_IMAGE_EXTRA_INSTALL += " packagegroup-edge-base"

# Observability tooling (htop, sysstat, trace-cmd, ...). Toggled by
# EDGE_ENABLE_OBSERVABILITY (profile-keyed default: prod=0, dev=1).
CORE_IMAGE_EXTRA_INSTALL += "${@bb.utils.contains('EDGE_ENABLE_OBSERVABILITY', '1', ' packagegroup-edge-observability', '', d)}"

# Container userspace is NOT installed here. It is an unconditional RDEPENDS
# of packagegroup-edge-base (installed above), so anything pulling the base
# packagegroup gets the container runtime whether or not it came through this
# class. One source, no second place to forget. See ADR-0012.

# sshd accepts keys only, so an image without a usable one has no SSH login.
def edge_ssh_pubkey_problem(d):
    import os, re
    path = d.getVar('EDGE_DEVEL_SSH_PUBKEY_FILE')
    if not path:
        return (
            "EDGE_DEVEL_SSH_PUBKEY_FILE is empty, and sshd accepts keys only.\n"
            "  Remove the override to use the key from scripts/ssh-key-init.sh."
        )
    if not os.path.isfile(path):
        return (
            "EDGE_DEVEL_SSH_PUBKEY_FILE does not exist: %s\n"
            "  Generate the SSH key with scripts/ssh-key-init.sh." % path
        )
    with open(path, errors='replace') as f:
        lines = [l.strip() for l in f if l.strip() and not l.startswith('#')]
    # The types sshd accepts (PubkeyAcceptedAlgorithms, edge-sshd-hardening).
    if not lines or not all(re.match(r'(ssh-mldsa44-ed25519|ssh-ed25519|ssh-rsa) [A-Za-z0-9+/]+=*( |$)', l) for l in lines):
        return (
            "EDGE_DEVEL_SSH_PUBKEY_FILE is not a list of ssh-mldsa44-ed25519,\n"
            "  ssh-ed25519 or ssh-rsa public keys, the types this image's sshd accepts: %s" % path
        )
    return None

# EDGE_DEFAULT_PASSWORD_HASH validation, three independent guards:
#  1. presence: empty / unset.
#  2. shell-escape: every `$` MUST be backslash-prefixed (`\$`).
#     extrausers.bbclass interpolates EXTRA_USERS_PARAMS into a shell
#     `var="…"` assignment; unescaped `$6$rounds=…$qO5…$Di…` has every `$X`
#     token expanded as a shell var ref and silently deleted. The /etc/shadow
#     entry parses but decodes to nothing.
#  3. format-shape: after the backslashes are conceptually stripped, the value
#     must match the sha512crypt grammar. This cannot catch "valid format but
#     wrong digest bytes" -- that stays the operator's discipline -- but every
#     other class of corruption is caught.
#
# Fatal as a do_rootfs prefunc, so no rootfs is assembled without a managed
# hash while the tree still parses without a private kas/local.yml. The
# anonymous function below warns at parse.
def edge_password_hash_problem(d):
    import re
    h = d.getVar('EDGE_DEFAULT_PASSWORD_HASH')
    if not h:
        return (
            "EDGE_DEFAULT_PASSWORD_HASH is unset.\n"
            "  Set it in kas/local.yml (operator-private; gitignored). See\n"
            "  kas/local.yml.example for the template. Generate a hash with:\n"
            "    openssl passwd -6 'your-password'\n"
            "  Building an image without a managed password hash would leave\n"
            "  default credentials in the artefact — refusing."
        )
    if re.search(r'(?<!\\)\$', h):
        return (
            "EDGE_DEFAULT_PASSWORD_HASH contains an unescaped '$' character.\n"
            "  Got: %s\n"
            "  Every '$' in the hash MUST be written as '\\$' so the shell\n"
            "  doesn't expand it as a variable reference during image\n"
            "  assembly. Example of CORRECT form:\n"
            "    \\$6\\$rounds=656000\\$<salt>\\$<digest>\n"
            "  See edge-users.inc for the full explanation." % h
        )
    stripped = h.replace('\\$', '$')
    if not re.match(r'^\$6\$(rounds=\d+\$)?[A-Za-z0-9./]{1,16}\$[A-Za-z0-9./]{86}$', stripped):
        return (
            "EDGE_DEFAULT_PASSWORD_HASH is not a valid sha512crypt digest.\n"
            "  Expected: \\$6\\$[rounds=N\\$]<salt 1-16>\\$<digest 86>\n"
            "  Got:      %s\n"
            "  Common mistakes:\n"
            "    - hand-edited digest bytes from a placeholder (superficially\n"
            "      looks valid, doesn't decode to any password — login fails\n"
            "      silently after boot)\n"
            "    - truncated digest segment (must be exactly 86 chars)\n"
            "    - characters outside the crypt(3) alphabet [A-Za-z0-9./]\n"
            "  Regenerate with:\n"
            "    openssl passwd -6 'your-password'\n"
            "  and paste the output with every '$' replaced by '\\$'." % h
        )
    return None

def edge_credential_problems(d):
    return [p for p in (edge_password_hash_problem(d), edge_ssh_pubkey_problem(d)) if p]

python edge_check_credentials() {
    problems = edge_credential_problems(d)
    if problems:
        bb.fatal("\n".join(problems))
}
do_rootfs[prefuncs] += "edge_check_credentials"
edge_check_credentials[vardeps] += "EDGE_DEFAULT_PASSWORD_HASH EDGE_DEVEL_SSH_PUBKEY_FILE"
# A new key at the same path must rebuild the rootfs.
do_rootfs[file-checksums] += "${@'%s:True' % d.getVar('EDGE_DEVEL_SSH_PUBKEY_FILE') if d.getVar('EDGE_DEVEL_SSH_PUBKEY_FILE') else ''}"

# Board contract and accelerator selection, both fail-closed. A missing
# conf/machine/include/edge-board-${MACHINE}.inc is otherwise silent (bitbake
# logs a failed soft include at debug2) and yields an unbootable image. An
# undeclared machine/accelerator pair is refused, never built without the
# accelerator.
python () {
    # Warn, not fatal: a whole-tree `bitbake -p` parses this class.
    # edge_check_credentials is the enforcing copy.
    for problem in edge_credential_problems(d):
        bb.warn("%s\n  This is fatal at do_rootfs; the image will not build."
                % problem)

    if not d.getVar('EDGE_BOARD_INC'):
        bb.fatal(
            "No board data for MACHINE = '%s'.\n"
            "  Expected: conf/machine/include/edge-board-%s.inc in a composed layer\n"
            "  (meta-edge-bsp owns these). It sets the slot devices, the\n"
            "  accelerator allowlist and the machine's extra image content.\n"
            "  A missing board file is silent in bitbake, hence this check."
            % (d.getVar('MACHINE'), d.getVar('MACHINE')))

    for entry in (d.getVar('EDGE_ACCEL_SUPPLEMENTARY_GROUPS') or '').split():
        if ':' not in entry or not all(entry.split(':', 1)):
            bb.fatal(
                "EDGE_ACCEL_SUPPLEMENTARY_GROUPS entry '%s' is malformed.\n"
                "  Expected \"group:user\" per entry, space separated."
                % entry)

    # Boot-chain family. A board from an unimplemented family (extlinux,
    # Jetson-class) must fail here naming the gap rather than build an image
    # whose verity table nothing loads or anchors. ADR-0016 adds uefi-uki.
    EDGE_BOOT_CHAINS_IMPLEMENTED = ("uboot-fit", "uefi-uki")
    chain = (d.getVar('EDGE_BOOT_CHAIN') or '').strip()
    if not chain:
        bb.fatal(
            "EDGE_BOOT_CHAIN is unset for MACHINE = '%s'.\n"
            "  Set it in conf/machine/include/edge-board-%s.inc.\n"
            "  Implemented: %s"
            % (d.getVar('MACHINE'), d.getVar('MACHINE'),
               ' '.join(EDGE_BOOT_CHAINS_IMPLEMENTED)))
    if chain not in EDGE_BOOT_CHAINS_IMPLEMENTED:
        bb.fatal(
            "EDGE_BOOT_CHAIN = '%s' is not implemented (MACHINE = '%s').\n"
            "  Implemented: %s\n"
            "  Each family has its own boot payload, trust anchor and\n"
            "  boot-count store (edge-ab-<family>.bbclass); there is no\n"
            "  fallback between them."
            % (chain, d.getVar('MACHINE'),
               ' '.join(EDGE_BOOT_CHAINS_IMPLEMENTED)))

    # Trust anchor (ADR-0016 §2): the boot stage that verifies the artifact
    # carrying the dm-verity root hash. "none" builds verity that detects
    # corruption without authenticating the rootfs; prod needs an explicit
    # waiver for it.
    EDGE_BOOT_ANCHORS = {
        "uboot-fit": ("loader-key", "hardware"),
        "uefi-uki": ("none", "hardware"),
    }
    anchor = (d.getVar('EDGE_BOOT_ANCHOR') or '').strip()
    if anchor not in EDGE_BOOT_ANCHORS[chain]:
        bb.fatal(
            "EDGE_BOOT_ANCHOR = '%s' is not valid for EDGE_BOOT_CHAIN = '%s'\n"
            "  (MACHINE = '%s'). Valid: %s. Set it in\n"
            "  conf/machine/include/edge-board-%s.inc."
            % (anchor, chain, d.getVar('MACHINE'),
               ' '.join(EDGE_BOOT_ANCHORS[chain]), d.getVar('MACHINE')))
    if (anchor == 'none' and d.getVar('EDGE_PROFILE') == 'prod'
            and d.getVar('EDGE_ALLOW_UNANCHORED_VERITY') != '1'):
        bb.fatal(
            "EDGE_BOOT_ANCHOR = 'none' on a prod image (MACHINE = '%s').\n"
            "  dm-verity on this image detects corruption of the rootfs; it\n"
            "  does not authenticate it: no boot stage verifies the root hash.\n"
            "  Set EDGE_ALLOW_UNANCHORED_VERITY = \"1\" in the board include to\n"
            "  accept that explicitly." % d.getVar('MACHINE'))

    accel = (d.getVar('EDGE_ACCEL') or 'none').strip()
    if accel == 'none':
        # Every board this distro targets carries an accelerator; an
        # accelerator-less image is a bring-up state, not a product.
        if d.getVar('EDGE_ALLOW_NO_ACCEL') == '1':
            bb.warn(
                "Building MACHINE = '%s' with NO accelerator because "
                "EDGE_ALLOW_NO_ACCEL = '1'.\n"
                "  This is a bring-up composition only -- board boot before "
                "its accelerator is integrated.\n"
                "  The resulting image cannot run inference and must not be "
                "treated as a product image."
                % d.getVar('MACHINE'))
            return
        bb.fatal(
            "No accelerator composed for MACHINE = '%s'.\n"
            "  EDGE_ACCEL is unset. The machine fragment composes its\n"
            "  accelerator (kas/machines/<board>.yml -> kas/accel/<name>.yml);\n"
            "  this machine declares EDGE_ACCEL_SUPPORTED = '%s'.\n"
            "  An image without its accelerator is refused rather than built.\n"
            "  For board bring-up before the accelerator is integrated, set\n"
            "  EDGE_ALLOW_NO_ACCEL = \"1\" explicitly and accept the warning."
            % (d.getVar('MACHINE'), d.getVar('EDGE_ACCEL_SUPPORTED') or ''))
    supported = (d.getVar('EDGE_ACCEL_SUPPORTED') or '').split()
    if accel not in supported:
        bb.fatal(
            "EDGE_ACCEL = '%s' is not supported on MACHINE = '%s'.\n"
            "  This machine declares EDGE_ACCEL_SUPPORTED = '%s'.\n"
            "  Either compose the matching machine, or drop the\n"
            "  kas/accel/%s.yml fragment from the composition.\n"
            "  Building without the accelerator is not a fallback."
            % (accel, d.getVar('MACHINE'), ' '.join(supported), accel))
}

# Accelerator packagegroup, named by derivation so a new vendor needs no edit
# here. Empty only in the EDGE_ALLOW_NO_ACCEL bring-up case, which the gate
# above has already warned about; every other path has a real accelerator.
CORE_IMAGE_EXTRA_INSTALL += "${@'' if (d.getVar('EDGE_ACCEL') or 'none') == 'none' else ' packagegroup-edge-accel-' + d.getVar('EDGE_ACCEL')}"

# Every kernel module in the image must carry a signature trailer. The image
# is built with MODULE_SIG_FORCE, so an unsigned .ko is a module that silently
# fails to load on the target rather than a build failure. Two signing paths
# feed the image -- Kbuild's MODULE_SIG_ALL for modules routed through
# modules_install, and edge-sign-kernel-module.inc for recipes that hand-install
# their .ko -- and neither proves the *image* is wholly signed. This does.
#
# Each signature must also name the module signing key: the signer serial
# (modinfo sig_key) equals EDGE_MODULE_SIG_KEY's cert serial, the key the
# kernel's built-in keyring holds. The signature itself is verified at load.
ROOTFS_POSTPROCESS_COMMAND += "edge_check_modules_signed;"
do_rootfs[depends] += "kmod-native:do_populate_sysroot openssl-native:do_populate_sysroot"

edge_check_modules_signed() {
    # No /lib/modules means no kernel packages landed. A monolithic kernel
    # still ships modules.order/modules.builtin there (kernel-base), so it
    # reaches the empty check below and fails: MODULE_SIG_FORCE images are
    # expected to carry modules.
    if [ ! -d ${IMAGE_ROOTFS}/lib/modules ]; then
        bbnote "No /lib/modules in the image; no kernel packages to verify."
        return
    fi

    # No $(( )) arithmetic anywhere in this function: bitbake parses shell
    # functions with pysh, which raises NotImplementedError on arithmetic
    # expansion. Collect the list and test it for emptiness instead of counting.
    kos=$(find ${IMAGE_ROOTFS}/lib/modules \
               -name '*.ko' -o -name '*.ko.gz' \
               -o -name '*.ko.xz' -o -name '*.ko.zst' 2>/dev/null)

    # An empty list would pass the loop below without inspecting anything.
    if [ -z "$kos" ]; then
        bbfatal "Module-signature check found no modules under /lib/modules, which exists. Either the modules are packaged under a name this check does not match, or kernel-modules did not land in the image."
    fi

    unsigned=""
    for ko in $kos; do
        case "$ko" in
            *.ko.gz)  dec="gzip -dc" ;;
            *.ko.xz)  dec="xz -dc"   ;;
            *.ko.zst) dec="zstd -dc" ;;
            *)        dec="cat"      ;;
        esac
        if ! $dec "$ko" | tail -c 40 | grep -qa "Module signature appended"; then
            unsigned="$unsigned $ko"
        fi
    done

    if [ -n "$unsigned" ]; then
        bbfatal "Unsigned kernel modules in the image; MODULE_SIG_FORCE would reject these at load time:$unsigned"
    fi

    want=$(openssl x509 -in "${EDGE_MODULE_SIG_KEY}" -noout -serial | sed 's/^serial=//; s/^0*//')
    if [ -z "$want" ]; then
        bbfatal "Cannot read the module signing cert serial from ${EDGE_MODULE_SIG_KEY}"
    fi
    tmpko=${WORKDIR}/edge-modsig-check.ko
    wrongkey=""
    for ko in $kos; do
        case "$ko" in
            *.ko.gz)  gzip -dc "$ko" > "$tmpko"; f="$tmpko" ;;
            *.ko.xz)  xz -dc "$ko" > "$tmpko"; f="$tmpko" ;;
            *.ko.zst) zstd -qdc "$ko" > "$tmpko"; f="$tmpko" ;;
            *)        f="$ko" ;;
        esac
        got=$(modinfo -F sig_key "$f" | tr -d ':' | sed 's/^0*//')
        if [ "$got" != "$want" ]; then
            wrongkey="$wrongkey ${ko#${IMAGE_ROOTFS}}(sig_key=$got)"
        fi
    done
    rm -f "$tmpko"
    if [ -n "$wrongkey" ]; then
        bbfatal "Kernel modules signed by a key other than the module signing key (serial $want); MODULE_SIG_FORCE rejects them at load:$wrongkey"
    fi
}


# Machine-specific image content, supplied by the board include. A distro
# class must not name a board; the board names what it needs.
CORE_IMAGE_EXTRA_INSTALL += " ${EDGE_MACHINE_EXTRA_INSTALL}"

# Proprietary accelerator stacks (EDGE_ACCEL_PROPRIETARY, set by the
# accelerator fragment) make the image non-redistributable: the recipes are
# publishable, the artifacts are not. A marker next to the image files in
# DEPLOY_DIR_IMAGE is what a release step checks before publishing anything.
EDGE_ACCEL_PROPRIETARY ??= "0"
IMAGE_POSTPROCESS_COMMAND:append = " edge_mark_proprietary_image;"
edge_mark_proprietary_image() {
    if [ "${EDGE_ACCEL_PROPRIETARY}" = "1" ]; then
        printf '%s\n' \
            "EDGE_ACCEL=${EDGE_ACCEL} carries proprietary vendor packages." \
            "This image, its rootfs and any bundle built from it are not redistributable." \
            > ${IMGDEPLOYDIR}/${IMAGE_NAME}.NOT-REDISTRIBUTABLE
    fi
}

# The podman package postinst enables podman.service globally for user managers
# with an explicit `systemctl --global enable`, which presets do not undo. Drop
# that link; the user preset (edge-systemd-presets) keeps preset-all from
# re-adding it, and podman.socket starts the service on demand.
ROOTFS_POSTPROCESS_COMMAND += "edge_user_podman_api_on_demand;"
edge_user_podman_api_on_demand() {
    if [ -e ${IMAGE_ROOTFS}${systemd_user_unitdir}/podman.service ]; then
        systemctl --root=${IMAGE_ROOTFS} --global disable podman.service
    fi
}
