#!/usr/bin/env bash
# verify: no script writes a temporary file at a predictable name such as /tmp/name.$$; temporary files come from mktemp, private to the operator
# tags: fast structure security
# phase: 3

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

cd "$MDB_ROOT" || exit 1

# The 2026-12-07 audit (P4): scripts/pitr wrote the binary-log replay, which
# is the recovered data as SQL, to /tmp/mdb-replay.$$.sql: a name anyone on
# the host can predict and pre-create, readable by them under the default
# umask, and left behind when the script was interrupted. A temporary file
# comes from mktemp (unpredictable, created 0600), and the script removes it
# on exit.

files=()
while IFS= read -r f; do
    head -1 "$f" | grep -qE '^#!.*(ba)?sh' || continue
    files+=("$f")
done < <(find scripts -type f ! -path 'scripts/verify/*' | sort)
(( ${#files[@]} >= 40 )) || vfail "found ${#files[@]} shell scripts under scripts/; expected at least 40, so the search is broken"

hits=""
for f in "${files[@]}"; do
    while IFS= read -r hit; do
        [[ -n "$hit" ]] || continue
        text="${hit#*:}"
        [[ "$text" =~ ^[[:space:]]*# ]] && continue
        hits="${hits}
       $f:$hit"
    done < <(grep -nE '/tmp/[^[:space:]"'"'"']*\$\$' "$f" || true)
done
[[ -z "$hits" ]] || vfail "temporary files at a predictable name (use mktemp, and remove them on exit):$hits"
vinfo "${#files[@]} shell scripts: no temporary file at a predictable /tmp name"
