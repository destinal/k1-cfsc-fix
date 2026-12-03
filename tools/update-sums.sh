#!/bin/sh
# Write the SHA-256 of every file under payload/ into install.sh's PAYLOAD_SUMS list.
# Run from the repository's top folder after changing anything in payload/.
set -eu
cd "$(dirname "$0")/.."
sums=$(cd payload && find . -type f | sed 's|^\./||' | LC_ALL=C sort | while read -r f; do
    printf '%s %s\n' "$(sha256sum "$f" | cut -c1-64)" "$f"; done)
python3 -I - "$sums" <<'PY'
import re, sys
p = 'install.sh'
s = open(p).read()
s2 = re.sub(r'PAYLOAD_SUMS="\n.*?\n"', lambda m: 'PAYLOAD_SUMS="\n' + sys.argv[1] + '\n"', s, count=1, flags=re.S)
assert s2 != s or sys.argv[1] in s
open(p, 'w').write(s2)
PY
echo "$sums"
