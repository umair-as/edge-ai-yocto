#!/usr/bin/env bash
# Generate the dev signing key for OP-TEE Trusted Applications: an RSA-4096
# private key that signs TAs, and its public half, built into the OP-TEE core.
# Idempotent: an existing private key is never replaced, because the BL32 on a
# board loads only TAs signed with the key it was built with.
#
# Output (gitignored under keys/):
#   keys/dev/optee/ta-signing.key       EDGE_OPTEE_TA_SIGN_KEY in edge-floor.inc
#   keys/dev/optee/ta-signing.pub.pem   EDGE_OPTEE_TA_PUBLIC_KEY in edge-floor.inc
#
# Dev key only; a release signs with a key held outside the build host.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIR="${1:-${REPO_ROOT}/keys/dev/optee}"
KEY="${DIR}/ta-signing.key"
PUB="${DIR}/ta-signing.pub.pem"

command -v openssl >/dev/null || { echo "openssl not found" >&2; exit 1; }
mkdir -p "$DIR"
chmod 0700 "$DIR"

tmp=$(mktemp "${DIR}/.ta-signing.XXXXXX")
trap 'rm -f "$tmp"' EXIT

if [ -f "$KEY" ]; then
    echo "TA signing key present: $KEY"
else
    openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:4096 -out "$tmp" 2>/dev/null
    chmod 0600 "$tmp"
    mv "$tmp" "$KEY"
    echo "generated TA signing key: $KEY"
fi

# Derived every run, so the public half cannot drift from the private key.
openssl pkey -in "$KEY" -pubout -out "$tmp"
if ! cmp -s "$tmp" "$PUB"; then
    chmod 0644 "$tmp"
    mv "$tmp" "$PUB"
fi
openssl pkey -pubin -in "$PUB" -outform DER | sha256sum | sed 's/ .*//; s/^/public key SHA-256: /'
