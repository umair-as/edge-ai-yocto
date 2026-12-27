#!/usr/bin/env bash
# Prompt for the serial console password (root + devel) and store its sha512crypt hash in
# kas/local.yml, with every `$` escaped as edge-image.bbclass requires. The
# password itself is never written or printed. SSH does not accept it.
#
# Usage: scripts/set-image-password.sh [FILE]     (default kas/local.yml)

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONF="${1:-${REPO_ROOT}/kas/local.yml}"

command -v openssl >/dev/null || { echo "openssl not found" >&2; exit 1; }
[ -f "$CONF" ] || { echo "$CONF not found; copy kas/local.yml.example first" >&2; exit 1; }

hash=$(openssl passwd -6)
[[ $hash =~ ^\$6\$[./0-9A-Za-z]+\$[./0-9A-Za-z]{86}$ ]] || { echo "no valid hash produced" >&2; exit 1; }

EDGE_HASH=$hash python3 - "$CONF" <<'PY'
import os
import re
import sys

path = sys.argv[1]
with open(path) as f:
    text = f.read()
line = '    EDGE_DEFAULT_PASSWORD_HASH = "%s"' % os.environ["EDGE_HASH"].replace("$", r"\$")
text, n = re.subn(r'^    (?:# )?EDGE_DEFAULT_PASSWORD_HASH = ".*"$', lambda m: line, text, flags=re.M)
if n != 1:
    sys.exit("expected one EDGE_DEFAULT_PASSWORD_HASH line in %s, found %d" % (path, n))
with open(path, "w") as f:
    f.write(text)
PY
chmod go-rwx "$CONF"
echo "Password hash stored in $CONF"
