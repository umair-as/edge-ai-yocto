# Sign Trusted Applications with the key the OP-TEE core trusts, read in place.
# Exported rather than passed in EXTRA_OEMAKE: a make argument would override
# the TA_SIGN_KEY that optee-test's subkey TAs set for themselves.
TA_SIGN_KEY:smarc-rzv2l = "${EDGE_OPTEE_TA_SIGN_KEY}"
export TA_SIGN_KEY

OPTEE_TA_KEY_CHECKSUM ?= ""
OPTEE_TA_KEY_CHECKSUM:smarc-rzv2l = "${EDGE_OPTEE_TA_SIGN_KEY}:True"
do_compile[file-checksums] += "${OPTEE_TA_KEY_CHECKSUM}"
do_compile:prepend:smarc-rzv2l() {
    if [ ! -f "${EDGE_OPTEE_TA_SIGN_KEY}" ]; then
        bbfatal "No TA signing key at ${EDGE_OPTEE_TA_SIGN_KEY}; run scripts/optee-ta-key-init.sh"
    fi
}
