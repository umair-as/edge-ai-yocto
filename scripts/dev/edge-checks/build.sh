#!/usr/bin/env bash
# Assembles one on-device check suite into a self-contained script on stdout,
# so a board runs it as `bash -s` on stdin:
#   <suite>/header.sh + lib.sh + <suite>/[0-9]*.sh (in name order) + entry point
#
#   scripts/dev/edge-checks/build.sh smoke | ssh devel@<board> bash -s
#   scripts/dev/edge-checks/build.sh verity | ssh devel@<board> bash -s
set -euo pipefail
shopt -s inherit_errexit

D=$(cd "$(dirname "$0")" && pwd)

# body <file>: the file without its leading shellcheck shell= directive.
body() { sed '1{/^# shellcheck shell=bash/d}' "$1"; }

suite=${1:-}
case "${suite}" in
    smoke | verity) ;;
    *) echo "usage: build.sh smoke|verity" >&2; exit 2 ;;
esac

# Built whole before printing: a failed read must not leave a runnable
# fragment on the pipe to the board.
assemble() {
    local m
    cat "${D}/${suite}/header.sh"
    printf '\n# ---------------- edge-checks/lib.sh ----------------\n\n'
    body "${D}/lib.sh"
    for m in "${D}/${suite}"/[0-9]*.sh; do
        printf '\n# ---------------- edge-checks/%s/%s ----------------\n\n' "${suite}" "$(basename "${m}")"
        body "${m}"
    done
    printf '\n# ---------------- entry point ----------------\n\n'
    printf 'if [ "${EDGE_CHECKS_SOURCE_ONLY:-0}" != 1 ]; then\n    edge_main "$@"\n    exit $?\nfi\n'
}
script=$(assemble; printf x)
printf '%s' "${script%x}"
