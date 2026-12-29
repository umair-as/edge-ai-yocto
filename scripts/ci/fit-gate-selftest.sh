#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
#
# Negative self-test for meta-edge-distro/scripts/edge-fit-gate.py. Builds
# throwaway keys, anchors and FITs in a temp dir and checks the gate accepts
# the good pair and rejects every bad one: optional key, missing anchor, wrong
# algo, untrusted key name, two keys without required-mode, and unsigned,
# foreign-signed, under-covered and tampered FITs.
#
#   scripts/ci/fit-gate-selftest.sh [--checker <fit_check_sign>]
#
# The checker defaults to the build's patched native fit_check_sign.
# Needs python3, openssl, mkimage, dtc, fdtput, fdtget. Exit 0 when every case matches.

set -u
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
GATE="$ROOT/meta-edge-distro/scripts/edge-fit-gate.py"
CHECKER=""
[ "${1:-}" = "--checker" ] && CHECKER=$2
if [ -z "$CHECKER" ]; then
    CHECKER=$(ls "$ROOT"/build/*/tmp/sysroots-components/x86_64/u-boot-tools-native/usr/bin/fit_check_sign 2>/dev/null | head -1)
fi
[ -x "$CHECKER" ] || { echo "no fit_check_sign (build u-boot-tools-native or pass --checker)" >&2; exit 2; }
for t in python3 openssl mkimage dtc fdtput fdtget; do
    command -v "$t" >/dev/null || { echo "missing tool: $t" >&2; exit 2; }
done

W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
cd "$W" || exit 2
mkdir keys
for k in good other; do
    openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out keys/$k.key 2>/dev/null
    openssl req -batch -new -x509 -key keys/$k.key -out keys/$k.crt -subj "/CN=$k" 2>/dev/null
done
# Exercise embedded NULs that shell command substitution would discard.
{ printf '\0kernel\0'; head -c 4088 /dev/urandom; } > kernel.bin
echo '/dts-v1/; / { model = "selftest"; };' | dtc -q -O dtb -o board.dtb -
echo '/dts-v1/; / { };' | dtc -q -O dtb -o empty.dtb -

its() { # key name, sign-images list
    cat <<EOF
/dts-v1/;
/ { description = "fit-gate selftest"; #address-cells = <1>;
  images {
    kernel-1 { data = /incbin/("kernel.bin"); type = "kernel"; arch = "arm64"; os = "linux"; compression = "none"; load = <0x0>; entry = <0x0>; hash-1 { algo = "sha256"; }; };
    fdt-1 { data = /incbin/("board.dtb"); type = "flat_dt"; arch = "arm64"; compression = "none"; hash-1 { algo = "sha256"; }; };
  };
  configurations { default = "conf-A";
    conf-A { description = "selftest"; kernel = "kernel-1"; fdt = "fdt-1";
      signature-1 { algo = "sha256,rsa2048"; key-name-hint = "$1"; sign-images = $2; }; };
  };
};
EOF
}
its good '"kernel", "fdt"' > good.its
its good '"kernel"'        > uncovered.its
its other '"kernel", "fdt"' > other.its
cp empty.dtb anchor.dtb
mkimage -q -f good.its -k keys -K anchor.dtb -r good.itb >/dev/null || exit 2
mkimage -q -f uncovered.its -k keys uncovered.itb >/dev/null || exit 2
cp empty.dtb other-anchor.dtb
mkimage -q -f other.its -k keys -K other-anchor.dtb -r other.itb >/dev/null || exit 2

cp good.itb unsigned.itb; fdtput -r unsigned.itb /configurations/conf-A/signature-1
python3 - <<'PYTHON' || exit 2
from pathlib import Path

fit = bytearray(Path("good.itb").read_bytes())
kernel = Path("kernel.bin").read_bytes()
if len(kernel) != 4096 or fit.count(kernel) != 1:
    raise SystemExit("expected one inline kernel payload")
fit[fit.index(kernel) + 64] ^= 1
Path("tampered.itb").write_bytes(fit)
PYTHON
cp good.itb changed-conf.itb || exit 2
fdtput -t s changed-conf.itb /configurations/conf-A description modified || exit 2
cp anchor.dtb optional.dtb; fdtput -d optional.dtb /signature/key-good required
cp anchor.dtb two-keys.dtb
mkimage -q -f other.its -k keys -K two-keys.dtb -r other2.itb >/dev/null || exit 2
cp two-keys.dtb two-keys-any.dtb; fdtput -t s two-keys-any.dtb /signature required-mode any

pass=0 fail=0
A=(--keyname good --algo "sha256,rsa2048" --bits 2048)
expect() { # pass|fail, description, gate args...
    local want=$1 desc=$2; shift 2
    if python3 "$GATE" "$@" >/dev/null 2>&1; then got=pass; else got=fail; fi
    if [ "$got" = "$want" ]; then pass=$((pass + 1)); echo "ok    $desc"
    else fail=$((fail + 1)); echo "WRONG $desc (expected $want, got $got)"; fi
}
expect pass "anchor: required key"                anchor --dtb anchor.dtb "${A[@]}"
expect fail "anchor: optional key"                anchor --dtb optional.dtb "${A[@]}"
expect fail "anchor: no /signature"               anchor --dtb empty.dtb "${A[@]}"
expect fail "anchor: wrong algo"                  anchor --dtb anchor.dtb --keyname good --algo sha256,rsa4096 --bits 4096
expect fail "anchor: signing key absent"          anchor --dtb other-anchor.dtb "${A[@]}"
expect fail "anchor: untrusted second key"        anchor --dtb two-keys-any.dtb "${A[@]}"
expect fail "anchor: two keys, no required-mode"  anchor --dtb two-keys.dtb "${A[@]}" --trusted good other
expect pass "anchor: two keys, required-mode any" anchor --dtb two-keys-any.dtb "${A[@]}" --trusted good other
expect pass "fit: signed"                         fit --dtb anchor.dtb --fit good.itb --checker "$CHECKER"
expect fail "fit: unsigned"                       fit --dtb anchor.dtb --fit unsigned.itb --checker "$CHECKER"
expect fail "fit: signed by another key"          fit --dtb anchor.dtb --fit other.itb --checker "$CHECKER"
expect fail "fit: signature omits the DTB"        fit --dtb anchor.dtb --fit uncovered.itb --checker "$CHECKER"
expect fail "fit: kernel byte changed"            fit --dtb anchor.dtb --fit tampered.itb --checker "$CHECKER"
expect fail "fit: signed configuration changed"   fit --dtb anchor.dtb --fit changed-conf.itb --checker "$CHECKER"
expect fail "fit: missing file"                   fit --dtb anchor.dtb --fit absent.itb --checker "$CHECKER"
echo "TOTAL pass=$pass fail=$fail (checker: $CHECKER)"
[ "$fail" -eq 0 ]
