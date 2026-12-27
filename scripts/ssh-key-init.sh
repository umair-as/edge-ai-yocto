#!/usr/bin/env bash
# Generate the SSH key pair for the devel account on every image, an
# ML-DSA-44/Ed25519 hybrid that needs OpenSSH 10.6 on the client. The private key
# stays outside the source tree; ssh-keygen asks for its passphrase. An existing
# private key is never replaced: boards accept only the key they were built with.
#
# Output:
#   ~/.ssh/edge_devel       private key
#   keys/dev/ssh/devel.pub  public keys baked into images, one per line
#                           (EDGE_DEVEL_SSH_PUBKEY_FILE in edge-users.inc)
#
# Another client, or one with an older OpenSSH, uses its own key: append its
# public half to devel.pub.
#
# Usage: scripts/ssh-key-init.sh [PRIVATE_KEY [PUBKEY_LIST]]

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
KEY="$(realpath -m "${1:-${HOME}/.ssh/edge_devel}")"
LIST="${2:-${REPO_ROOT}/keys/dev/ssh/devel.pub}"

case "$KEY" in
    "$(realpath "$REPO_ROOT")"/*) echo "refusing to put a private key in the source tree: $KEY" >&2; exit 1 ;;
esac
ssh -Q key 2>/dev/null | grep -qx ssh-mldsa44-ed25519 || {
    echo "no ML-DSA key support here: OpenSSH 10.6 or newer needed" >&2; exit 1; }

if [ -f "$KEY" ]; then
    echo "SSH key present: $KEY"
    [ -f "$KEY.pub" ] || ssh-keygen -y -f "$KEY" > "$KEY.pub"
else
    install -d -m 0700 "$(dirname "$KEY")"
    ssh-keygen -t mldsa44-ed25519 -C edge-devel -f "$KEY"
fi

mkdir -p "$(dirname "$LIST")"
touch "$LIST"
grep -qxFf "$KEY.pub" "$LIST" || cat "$KEY.pub" >> "$LIST"
echo "Public keys for the images, $LIST:"
ssh-keygen -lf "$LIST"
echo "Log in with: ssh -i $KEY -o IdentitiesOnly=yes devel@<board>"
