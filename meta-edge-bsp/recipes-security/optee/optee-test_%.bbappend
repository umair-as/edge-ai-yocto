# Opt smarc-rzv2l into meta-arm's optee-test (xtest). The base recipe sets
# COMPATIBLE_MACHINE ?= "invalid" (see
# meta-arm/meta-arm/recipes-security/optee/optee.inc:6) and expects BSP
# layers to opt in per machine.
#
# xtest is the OP-TEE conformance suite — GP TEE Internal API tests,
# crypto regression, IPC stress, etc. ~10 MB binary; only on the dev
# image (edge-image-dev), not in the base. ABI: meta-arm pins this to
# v4.9.0; optee-os here is on the Renesas 4.8.0/rz fork. Same client-side
# ABI stability argument as optee-client (see optee-client_%.bbappend).
COMPATIBLE_MACHINE:smarc-rzv2l = "smarc-rzv2l"

require optee-ta-signing.inc

# xtest's "Test subkey verification" case fails by design: its subkeys chain to
# the default TA key, and their private halves are published in optee_test.
# Signing them with EDGE_OPTEE_TA_SIGN_KEY would make the core trust them.
