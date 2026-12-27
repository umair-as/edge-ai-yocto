# The key the OP-TEE core accepts Trusted Applications from. Upstream defaults
# to keys/default_ta.pem, whose private half is published. Only the public half
# is passed: TA_SIGN_KEY is copied into the TA dev kit (ta/ta.mk), and with it
# into the sysroot, a package and sstate.
EXTRA_OEMAKE:append:smarc-rzv2l = " TA_PUBLIC_KEY=${EDGE_OPTEE_TA_PUBLIC_KEY}"

OPTEE_TA_KEY_CHECKSUM ?= ""
OPTEE_TA_KEY_CHECKSUM:smarc-rzv2l = "${EDGE_OPTEE_TA_PUBLIC_KEY}:True"
do_compile[file-checksums] += "${OPTEE_TA_KEY_CHECKSUM}"
do_compile:prepend:smarc-rzv2l() {
    if [ ! -f "${EDGE_OPTEE_TA_PUBLIC_KEY}" ]; then
        bbfatal "No TA public key at ${EDGE_OPTEE_TA_PUBLIC_KEY}; run scripts/optee-ta-key-init.sh"
    fi
}
