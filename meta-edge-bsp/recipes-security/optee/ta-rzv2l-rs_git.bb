SUMMARY = "Device signer Trusted Application and client for the RZ/V2L"
DESCRIPTION = "OP-TEE Trusted Application in Rust that holds an ECDSA P-256 \
device key and signs SHA-256 digests with it, with its Linux client."
HOMEPAGE = "https://github.com/umair-as/ta-rzv2l-rs"
SECTION = "console/utils"
LICENSE = "Apache-2.0"
LIC_FILES_CHKSUM = "file://LICENSE;md5=3b83ef96387f14655fc854ddc3c6bd57"

SRC_URI = "git://github.com/umair-as/ta-rzv2l-rs.git;protocol=https;branch=main"
SRCREV = "d4ecee46c51de280e8e41d5c45e45fffcb4953ba"
PV = "0.1.0+git"

require ${BPN}-crates.inc

# The TA is built for one OP-TEE build: the pin in optee-os-tadevkit_%.bbappend.
COMPATIBLE_MACHINE = "smarc-rzv2l"
PACKAGE_ARCH = "${MACHINE_ARCH}"

DEPENDS = "optee-client optee-os-tadevkit python3-cryptography-native"

inherit cargo cargo-update-recipe-crates python3native

require optee-ta-signing.inc

# python3-cryptography-native needs OpenSSL's legacy provider module path.
export OPENSSL_MODULES = "${STAGING_LIBDIR_NATIVE}/ossl-modules"

# Read by the SDK's build scripts.
export TA_DEV_KIT_DIR = "${STAGING_INCDIR}/optee/export-user_ta"
export OPTEE_CLIENT_EXPORT = "${STAGING_DIR_HOST}"

# Two crates, each with its own manifest and Cargo.lock.
CARGO_SRC_DIR = "signer/host"
CARGO_BUILD_FLAGS = "-v --frozen --target ${RUST_HOST_SYS} ${BUILD_MODE}"
# Upstream strips; packaging splits the debug info itself.
export CARGO_PROFILE_RELEASE_STRIP = "false"

# The SDK derives linker flag syntax from the linker's file name: a name ending
# in "ld" gets raw ld options. RUST_TARGET_CCLD ends in "ccld" but is gcc.
do_compile() {
    oe_cargo_build --manifest-path=${S}/signer/host/Cargo.toml
    oe_cargo_build --manifest-path=${S}/signer/ta/Cargo.toml \
        --config "target.${RUST_HOST_SYS}.linker=\"${RUST_TARGET_CC}\""

    uuid=$(cat ${S}/signer/uuid.txt)
    ${OBJCOPY} --strip-unneeded ${B}/target/${CARGO_TARGET_SUBDIR}/ta ${B}/ta.stripped
    python3 ${TA_DEV_KIT_DIR}/scripts/sign_encrypt.py --uuid "$uuid" \
        --key "${TA_SIGN_KEY}" --in ${B}/ta.stripped --out ${B}/$uuid.ta
}

do_install() {
    uuid=$(cat ${S}/signer/uuid.txt)
    install -D -m 0444 ${B}/$uuid.ta ${D}${nonarch_base_libdir}/optee_armtz/$uuid.ta
    install -d ${D}${bindir}
    install -m 0755 ${B}/target/${CARGO_TARGET_SUBDIR}/signer-client ${D}${bindir}/
    install -m 0755 ${B}/target/${CARGO_TARGET_SUBDIR}/ta-probe ${D}${bindir}/
}

# ta-probe sends malformed requests to the TA; the board test uses it.
PACKAGES =+ "${PN}-probe"
SUMMARY:${PN}-probe = "Negative-test client for the device signer TA"
FILES:${PN}-probe = "${bindir}/ta-probe"
RDEPENDS:${PN}-probe = "${PN}"

FILES:${PN} += "${nonarch_base_libdir}/optee_armtz"
RDEPENDS:${PN} = "optee-client"
