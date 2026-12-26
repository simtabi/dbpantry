#!/usr/bin/env bash
# verify: every script that reads a file's mode tries GNU stat before BSD's, whose -f means the file system on Linux
# tags: structure fast
# phase: 1

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# Escaped bug (first full live run on Linux, 2026-12-26): five checks read a
# mode with `stat -f '%Lp' F || stat -c '%a' F`. GNU stat takes -f as "file
# system", prints six lines about it for F and exits 1, so the fallback's
# answer came after them and "600" never matched. They passed on macOS only.
re="stat -f ['\"]?%.*\|\|[[:space:]]*stat -c"
grep -qE "$re" <<<"m=\$(stat -f '%Lp' f 2>/dev/null || stat -c '%a' f)" || vfail "the pattern misses a planted BSD-first stat"
! grep -qE "$re" <<<"stat -c '%a' f 2>/dev/null || stat -f '%Lp' f" || vfail "the pattern flags the right order"

cd "$MDB_ROOT/scripts" || exit 1
n=0 bad=""
while IFS= read -r -d '' f; do
    [[ "$f" != */160-* ]] || continue
    n=$(( n + 1 ))
    while IFS= read -r hit; do bad+="      ${f#./}:$hit"$'\n'; done < <(grep -nE "$re" "$f" || true)
done < <(find . -type f -print0)
(( n >= 200 )) || vfail "inspected only $n files; the search no longer finds the scripts"
[[ -z "$bad" ]] || vfail "BSD's stat is tried before GNU's:
${bad}       use file_mode (scripts/verify/lib.sh), or put stat -c first"

tmp="$(mktemp "${TMPDIR:-/tmp}/mdb-mode.XXXXXX")"
add_cleanup "rm -f '$tmp'"
chmod 640 "$tmp"
[[ "$(file_mode "$tmp")" == 640 ]] || vfail "file_mode reads '$(file_mode "$tmp")' for a file with mode 640"
vinfo "$n files inspected, and file_mode reads 640 here"
