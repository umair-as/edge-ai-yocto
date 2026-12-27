# shellcheck shell=bash
# Source this file to make standalone `kas` invocations behave the same
# as they do under `make`. Idempotent.
#
#   . scripts/env.sh
#   kas shell -c 'bitbake -e | grep DL_DIR'
#
# Why this exists:
#   The Makefile exports KAS_WORK_DIR + KAS_REPO_REF_DIR only to its own
#   sub-processes. Standalone `kas shell` invocations in an interactive
#   shell don't inherit make's environment, so kas falls back to its
#   defaults (KAS_WORK_DIR = CWD = repo root) and re-clones every
#   upstream layer in-tree. Sourcing this file once per shell session
#   lifts the same env into shell scope and avoids the in-tree pollution.
#
# Defaults match Make. The reference cache can be shared. A linked checkout
# always uses its own layer clones, even when the shell came from another tree.

_EDGE_REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

if [ -f "${_EDGE_REPO_ROOT}/.git" ]; then
    export KAS_WORK_DIR="${_EDGE_REPO_ROOT}/.kas"
else
    export KAS_WORK_DIR="${KAS_WORK_DIR:-${_EDGE_REPO_ROOT}/.kas}"
fi
# Optional cache: empty on a host without it, and kas then clones in full.
if [ -z "${KAS_REPO_REF_DIR:-}" ] && [ -d /mnt/yocto-nvme/layers-wrynose ]; then
    KAS_REPO_REF_DIR=/mnt/yocto-nvme/layers-wrynose
fi
export KAS_REPO_REF_DIR="${KAS_REPO_REF_DIR:-}"
# build/<BOARD>/, as the Makefile resolves it. Always derived from BOARD: an
# inherited KAS_BUILD_DIR (direnv, a shell used for another board) would run
# this board's kas config in the other board's tree.
export KAS_BUILD_DIR="${_EDGE_REPO_ROOT}/build/${BOARD:-rzv2l}"

# kas refuses to start if KAS_WORK_DIR doesn't exist (kas/context.py:
# os.path.abspath but no mkdir). Makefile creates it as an order-only
# prereq; replicate for shell-scope invocations.
mkdir -p "${KAS_WORK_DIR}"

echo "edge-ai-yocto kas env loaded:"
echo "  KAS_WORK_DIR=${KAS_WORK_DIR}"
echo "  KAS_BUILD_DIR=${KAS_BUILD_DIR}"
echo "  KAS_REPO_REF_DIR=${KAS_REPO_REF_DIR}"

unset _EDGE_REPO_ROOT
