#!/usr/bin/env bash
# Refuse vendor archives and prebuilt objects, by path.
#
# The Renesas secure-IP archive is closed-licensed and sits in the tree at
# build time. .gitignore does not stop `git add -f`, and a commit pushed to a
# pull request stays public after main is rewritten.
#
# Invoked by pre-commit with the staged paths and by scripts/ci/repo-lint.sh
# with every tracked path. With no arguments it reads the staged paths.
#
# Bypass: git commit --no-verify (skips every hook, not just this one).
set -euo pipefail

files=("$@")
if [ "${#files[@]}" -eq 0 ]; then
    mapfile -d '' -t files < <(git diff --cached --name-only -z --diff-filter=ACMR)
fi

shopt -s nocasematch
re='\.(a(\.[0-9]+)*|o|so(\.[0-9]+)*|ko|elf|zip|7z|rpm|deb|ipk|whl|tar|tgz|tar\.(gz|xz|bz2|zst))$'
vendor='(^|/)[^/]*(secureip-library|libr_secure_ip)[^/]*$'
blocked=""
for f in "${files[@]}"; do
    if [[ $f =~ $re || $f =~ $vendor ]]; then
        blocked+="    $f"$'\n'
    fi
done

if [ -n "$blocked" ]; then
    printf 'BLOCKED: vendor archive or prebuilt object:\n%s' "$blocked" >&2
    printf 'Unstage it: git restore --staged <file>\n' >&2
    exit 1
fi
