#!/bin/bash
# Seed an agent worktree with the operator's kas/local.yml and verify the
# shared Yocto caches are wired, so builds restore from sstate instead of
# compiling cold (minutes vs hours).
#
# Usage (from the MAIN checkout root):
#   .claude/skills/yocto-worktree/scripts/seed-and-verify.sh <worktree-dir>
#   e.g. ... .claude/worktrees/agent-abc123
#   e.g. ... .claude/worktrees/drpai-bench
#
# Exit codes:
#   0  seeded; DL_DIR and SSTATE_DIR exist outside the worktree
#   1  usage / missing prerequisites (fix before building)
#   2  cache verification failed — do NOT start a build

set -uo pipefail

die() { echo "ERROR: $*" >&2; exit 1; }

[ $# -eq 1 ] || die "usage: $0 <worktree-dir>"
WT=$1
[ -d "$WT" ] || die "worktree dir not found: $WT"
[ -f scripts/env.sh ] || die "scripts/env.sh not found — run this from the main checkout root"
# No local.yml means no shared-cache config exists to copy. Inventing cache
# paths here would silently produce an hours-long cold build; the operator
# owns this file (see kas/local.yml.example).
[ -f kas/local.yml ] || die "kas/local.yml missing in the main checkout — stop and ask the operator"

WT=$(cd "$WT" && pwd -P) || die "cannot resolve worktree"
board=${BOARD:-rzv2l}
[ -f "$WT/scripts/env.sh" ] && [ -f "$WT/kas/machines/$board.yml" ] ||
    die "$WT has no environment script or machine fragment for $board"

if [ ! -e "$WT/kas/local.yml" ] && [ ! -L "$WT/kas/local.yml" ]; then
    cp kas/local.yml "$WT/kas/local.yml" || die "failed to copy kas/local.yml"
    echo "seeded: $WT/kas/local.yml"
else
    echo "using existing $WT/kas/local.yml"
fi

# Copy the RZ/V2L vendor inputs that a new checkout cannot get from Git.
if [ "$board" = rzv2l ]; then
    recipe=meta-edge-bsp/dynamic-layers/meta-rz-bsp/recipes-security/libsecureip
    if [ -f "$WT/$recipe/libsecureip.bb" ]; then
        for archive in "$recipe"/files/renesas-secureip-library*.tar.gz; do
            [ -f "$archive" ] || continue
            [ ! -e "$WT/$archive" ] && [ ! -L "$WT/$archive" ] || continue
            mkdir -p "$WT/$recipe/files" && cp -p "$archive" "$WT/$archive" ||
                die "failed to copy ${archive##*/}"
            echo "seeded: $archive"
        done
    fi
fi

cd "$WT" || die "cannot cd into $WT"

export BOARD="$board" KAS_WORK_DIR="$WT/.kas" KAS_BUILD_DIR="$WT/build/$board"
for path in .kas build "build/$board"; do
    [ ! -L "$path" ] || die "$WT/$path is a symlink; expected a worktree-local directory"
done
mkdir -p "$KAS_WORK_DIR" "$KAS_BUILD_DIR" || die "cannot create worktree build directories"
stack=$(make --no-print-directory -s stack BOARD="$board") || exit 2
if ! vars=$(. scripts/env.sh && kas shell -c 'bitbake-getvar DL_DIR && bitbake-getvar SSTATE_DIR' "$stack" |
    grep -E '^(DL_DIR|SSTATE_DIR)='); then
    echo "ERROR: could not read DL_DIR/SSTATE_DIR for $board in $WT" >&2
    exit 2
fi
echo "$vars"

# A cache dir under this worktree's own build/ means local.yml did not take
# effect (bitbake fell back to ${TOPDIR}-relative defaults) — cold build.
bad=0
for v in DL_DIR SSTATE_DIR; do
    val=$(printf '%s\n' "$vars" | sed -n "s/^$v=\"\(.*\)\"$/\1/p")
    case $val in
        /*) val=$(realpath -m -- "$val") ;;
        *) echo "ERROR: $v is not an absolute path"; bad=1; continue ;;
    esac
    case $val in
        "$WT"|"$WT"/*) echo "ERROR: $v=$val is inside the worktree"; bad=1; continue ;;
    esac
    # An unmounted cache drive leaves a path that looks right and holds nothing.
    if [ -d "$val" ]; then
        echo "OK: $v=$val"
    else
        echo "ERROR: $v=$val does not exist (cache drive not mounted?)"; bad=1
    fi
done
[ "$bad" -eq 0 ] || exit 2
echo "cache directories exist outside the worktree; their contents are not checked"
